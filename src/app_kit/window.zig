//! An xdg-toplevel host for apps drawn with Cairo and the shared `ui`
//! widgets: registry, fractional scale, server- or client-side decorations
//! (a titlebar with a close button and resize edges when the compositor does
//! not decorate), cursor shapes, keyboard with compose and key repeat, theme
//! reloads, and a released-buffer render loop that sleeps while idle.
//!
//! `run(App, &app, init, options)` drives an `App` the caller owns. The App
//! keeps its state in these fields, which the host reads and writes:
//!   w, h: i32 (content size, below the titlebar), scale: i32, density: f64,
//!   dirty, closed, suspended, focused, ctrl, shift, alt: bool
//! and provides:
//!   getTitle(*App) [*:0]const u8, requestClose(*App), setSuspended(*App, bool),
//!   cancelDrag(*App), resize(*App, i32, i32), handleMotion(*App, f64, f64),
//!   handleButton(*App, u32, bool), handleKey(*App, u32 keysym, []const u8 text),
//!   keyRepeats(*App, u32, []const u8) bool, cursorName(*App) [*:0]const u8,
//!   render(*App, *cairo_t). The buffer is reused and still holds an earlier
//!   frame: paint every pixel, and replace (CAIRO_OPERATOR_SOURCE) a translucent
//!   background rather than blending over it.
//! Optional: handleAxis(*App, dx: f64, dy: f64) for wheel and touchpad scrolling
//! (surface units, positive dy is down);
//!   holdFrame(*App) bool to retain the last frame while still polling input;
//!   takeBell(*App) bool to consume one request for the compositor's bell;
//!   translateKeysym(*App, *c.xkb_state, u32 keycode, u32 keysym) u32
//!   for app-specific shortcut lookup on key presses and repeats;
//!   themeChanged(*App) after a live theme reload (a frame follows anyway);
//!   onLoop(*App, now_ms: i64), every loop iteration before anything is drawn:
//!   take what workers finished and step animations that run on a clock;
//!   pointerLeave(*App) when the pointer leaves the window (after cancelDrag);
//!   handleAxisSource(*App, wl.Pointer.AxisSource) and
//!   handleAxisStop(*App, horizontal: bool) for touchpad gestures: where the
//!   following handleAxis motion comes from, and when the finger lifts;
//!   repaintPending(*const App) bool, with frameDamage: true draws a frame
//!   although `dirty` is false, no sooner than the compositor's next frame
//!   callback, for small repaints that would otherwise follow the pointer rate;
//!   returnFocusAppId(*App) ?[*:0]const u8 and returnFocusToken(*App, []const u8):
//!   on closing, ask for an xdg-activation token for that app, keep the window
//!   until it arrives and hand it over;
//!   pollFds(*App, []c.struct_pollfd) usize to add up to 8 descriptors of the
//!   App's own to the loop (override the capacity with `poll_slots`),
//!   pollReady(*App, []const c.struct_pollfd) called
//!   with them (and their revents, zero on a timeout) after every poll, and
//!   timeoutMs(*App, now_ms: i64) ?i64 for the App's next deadline;
//!   pasteText(*App, []const u8) for a plain-text clipboard, with fields
//!   clipboard_revision: u64 (bump it to publish clipboardText(*App) []const u8)
//!   and paste_requested: bool (set it to get the selection in pasteText);
//!   primarySelectionText(*App, Allocator) ![]u8 and pastePrimary(*App, []const u8)
//!   for primary selection. Pointer handlers set primary_copy_requested or
//!   primary_paste_requested to publish or paste with that input event;
//!   fileDropTarget(*App, f64, f64) ?u64 and receiveFileDrop(*App, u64, []const u8) bool
//!   to accept copy-only URI-list drops at a content position, with a token kept until delivery;
//!   frameDamage(*App) ui.repaint.Region, called right before each render,
//!   for partial repaints: what the App draws differently since its previous
//!   frame (content coordinates, logical pixels; focus changes included;
//!   `.whole` for everything). render then runs clipped to that plus what the
//!   recycled buffer missed, and should skip drawing outside the clip; only
//!   that much is damaged. Without it every frame is a full repaint;
//!   animating: bool, set (in render or frameDamage) while an animation needs
//!   another frame: the commit asks for a frame callback and its arrival sets
//!   `dirty`, so animations step with the display instead of a timer.
//!   titlebarTabHandler(*App) ui.client_tabs.Handler, setTitlebarTabs(*App, bool)
//!   and publishTitlebarTabs(*App, *ui.client_tabs) for a client-owned tab strip;
//!   Opt in to checked local header tabs with headerTabList, headerSelectedId,
//!   headerAction, takeHeaderDamage, header_strip, header_dirty, and the
//!   extended setTitlebarTabs(*App, bool, f64) and publishTitlebarTabs(*App,
//!   *ui.client_tabs, bool) methods (the last bool is actual SSD ownership).
//!   canTransferTab(*const App, u32) bool, initDetached(*const App) App,
//!   transferTab(*App, *App, u32, u32) !bool, deinit(*App), and a `tab_transfer`
//!   field of type ?TabTransfer for moving live tabs between windows. The host
//!   owns and deinitializes the apps it creates for detached tabs;
//!   takeNewWindow(*App) !?App and deinit(*App) to open a new app window.
//!   The host consumes requests between event-loop iterations and owns the result;
//!   composition(*App) ?Composition, commitComposition(*App, []const u8) and
//!   setPreedit(*App, Preedit) for input methods (window_text_input.zig).
//!   inhibitShortcuts(*App) bool: while true, the compositor's own shortcuts go to
//!   this window too, for recording one;
//!   minimumSize(*App) [2]i32: replaces Options.min_width and min_height, and may change;
//!   placed: bool: the compositor chose the size (maximized, tiled, fullscreen);
//!   takeActivationToken(*App) ?[:0]const u8: raise and focus this window with a
//!   token another process was given;
//!   keyEvent(*App, KeyEvent): each press, repeat and release, before handleKey.
//!   modifiersChanged(*App, *xkb_state): after the state has the new modifiers.
//!   inspectionSnapshot(*App, Allocator, i32 titlebar_height, u32 offset, u32 count)
//!   !ui.client_inspection.Snapshot for read-only, surface-local automation
//!   geometry. The host passes the height of its own client-side titlebar.
//! getTitle is read every loop iteration and the title resent when it changes.
//! Set `dirty` to get a frame and `closed` to close the window.
const std = @import("std");
const ui = @import("ui");
const ClientCursor = ui.client_cursor;
const wl = @import("wayland").client.wl;
const xdg = @import("wayland").client.xdg;
const wp = @import("wayland").client.wp;
const zxdg = @import("wayland").client.zxdg;
const zwp = @import("wayland").client.zwp;
const c = @import("c_gfx");
const key_repeat = ui.key_repeat;
const Outputs = @import("window_outputs.zig").Outputs;
const Pool = ui.window_buffer.Pool;
const clipboard = @import("window_clipboard.zig");
const Clipboard = clipboard.Clipboard;
pub const clipboard_limit = clipboard.limit;
const text_input = @import("window_text_input.zig");
pub const Composition = text_input.Composition;
pub const Preedit = text_input.Preedit;
pub const TabTransfer = union(enum) {
    tear_off: u32,
    drop: struct { id: u32, target: *@import("wayland").client.rediwm.TitlebarTabsV1, index: u32 },
};
pub const KeyEvent = @import("window_keyboard.zig").KeyEvent;
/// Descriptors an App may add through `pollFds`.
pub const app_poll_slots = 8;
const a = std.heap.c_allocator;

// A window with no server-side decorations must draw its own titlebar so it
// stays usable (movable, closable) on compositors that don't implement
// zxdg-decoration, e.g. GNOME/Mutter.
pub fn csdTitlebarHeight() i32 {
    return ui.decoration_policy.headerHeight(.client_side, false);
}

const DecorationMode = @import("ui").decoration_policy.Mode;

pub const Options = struct {
    /// xdg app id; also names the desktop entry the shell matches.
    app_id: [:0]const u8,
    header_icon_context: ?*anyopaque = null,
    header_icon: ?*const fn (?*anyopaque, f64) ui.tab_strip.Leading = null,
    /// First size when the compositor leaves it to us, shrunk to fit the output.
    default_width: i32 = 640,
    default_height: i32 = 480,
    /// Room the first size leaves on the output for frames and the taskbar.
    output_margin: [2]i32 = .{ 160, 200 },
    min_width: i32 = 280,
    min_height: i32 = 200,
    /// False draws the titlebar even where the compositor would, for testing
    /// that titlebar.
    server_decorations: bool = true,
};

pub fn run(comptime App: type, app: *App, init: std.process.Init, options: Options) !void {
    return Host(App).run(app, init, options);
}

pub fn Host(comptime App: type) type {
    return struct {
        const Client = @This();

        registry: ?*wl.Registry = null,
        options: Options,
        compositor: ?*wl.Compositor = null,
        shm: ?*wl.Shm = null,
        outputs: Outputs = .{},
        scale: i32 = 1,
        density: f64 = 1,
        seat: ?*wl.Seat = null,
        pointer: ?*wl.Pointer = null,
        keyboard: ?*wl.Keyboard = null,
        input_serial: u32 = 0,
        wm_base: ?*xdg.WmBase = null,
        activation: ?*xdg.ActivationV1 = null,
        inhibit_manager: ?*zwp.KeyboardShortcutsInhibitManagerV1 = null,
        inhibitor: ?*zwp.KeyboardShortcutsInhibitorV1 = null,
        return_token: ?*xdg.ActivationTokenV1 = null,
        return_done: bool = false,
        viewporter: ?*wp.Viewporter = null,
        viewport: ?*wp.Viewport = null,
        fractional_manager: ?*wp.FractionalScaleManagerV1 = null,
        fractional: ?*wp.FractionalScaleV1 = null,
        preferred_density: ?f64 = null,
        decoration_manager: ?*zxdg.DecorationManagerV1 = null,
        surface: *wl.Surface = undefined,
        xdg_surface: *xdg.Surface = undefined,
        xdg_toplevel: *xdg.Toplevel = undefined,
        decoration: ?*zxdg.ToplevelDecorationV1 = null,
        decoration_mode: DecorationMode = .unknown,
        fullscreen: bool = false,
        tabs: ui.client_tabs = .{},
        header_painted: if (has_header_tabs) ?ui.tab_strip.Painted else void = if (has_header_tabs) null else {},
        chrome_primary: ui.decoration_policy.Primary = .{},
        inspection: if (has_inspection) ui.client_inspection else void = if (has_inspection) .{} else {},
        pointer_x: f64 = 0,
        pointer_y: f64 = 0,
        cursor: ClientCursor = .{},
        inside: bool = false,
        configured: bool = false,
        owned_app: bool = false,
        poll_count: usize = 0,
        buffers: Pool = .{},
        applied_scale: i32 = 0,
        xkb_context: ?*c.xkb_context = null,
        xkb_state: ?*c.xkb_state = null,
        key_repeat: key_repeat.KeyRepeat = .{},
        compose: ui.compose.Compose = .{},
        /// LC_CTYPE of the session; picks the Compose table (´+c is ç in pt_BR).
        locale: []const u8 = "",
        app: *App,
        close_button: ui.layout.Widget = .{ .kind = .{ .button = .{ .variant = .chrome, .icon = .close, .label = "" } } },
        chrome_input: ui.input.Dispatcher = .{},
        selections: *Selections,
        system_bell: ?*xdg.SystemBellV1 = null,
        text_input: if (has_text_input) text_input.TextInput(App) else void = if (has_text_input) .{} else {},
        clipboard_revision: u64 = 0,
        minimum_header_sent: i32 = -1,
        minimum_sent: [2]i32 = .{ 0, 0 },
        /// The title last sent, to resend only a changed one.
        title: ?[:0]u8 = null,
        /// What the host itself changed (configure, scale, theme, titlebar),
        /// in surface coordinates; the App reports its own (`frameDamage`).
        damage: ui.repaint.Region = .whole,
        /// The pending frame callback, while an App animation waits for the display.
        frame_callback: ?*wl.Callback = null,

        pub const has_clipboard = @hasDecl(App, "pasteText");
        pub const has_bell = @hasDecl(App, "takeBell");
        pub const has_file_drop = @hasDecl(App, "fileDropTarget") and @hasDecl(App, "receiveFileDrop");
        pub const has_primary = @hasDecl(App, "primarySelectionText");
        pub const primary_slots = if (has_primary) clipboard.slots else 0;
        pub const has_inspection = @hasDecl(App, "inspectionSnapshot");
        pub const has_tabs = @hasDecl(App, "titlebarTabHandler");
        pub const has_header_tabs = has_tabs and @hasDecl(App, "headerTabList");
        pub const has_text_input = @hasDecl(App, "composition");
        pub const poll_slots = if (@hasDecl(App, "poll_slots")) App.poll_slots else app_poll_slots;
        pub const has_damage = @hasDecl(App, "frameDamage");
        pub const has_animation = @hasField(App, "animating");
        pub const has_pending_repaint = @hasDecl(App, "repaintPending");
        pub const has_return_focus = @hasDecl(App, "returnFocusAppId");

        /// Selection sources and devices belong to the Wayland connection.
        /// Keep them alive when a tab transfer closes a window.
        pub const Selections = struct {
            windows: *const std.ArrayList(*Client),
            clipboard: Clipboard = .{},
            primary: if (has_primary) clipboard.PrimarySelection else void = if (has_primary) .{} else {},
            paste_target: ?*Client = null,
            primary_target: ?*Client = null,

            pub fn deinit(state: *Selections) void {
                state.clipboard.deinit();
                if (has_primary) state.primary.deinit();
            }

            fn dropHandlerFor(owner: *anyopaque, surface: *wl.Surface) ?clipboard.DropHandler {
                const state: *Selections = @ptrCast(@alignCast(owner));
                for (state.windows.items) |window| if (window.surface == surface) return .{
                    .owner = window,
                    .target = fileDropTarget,
                    .receive = receiveFileDrop,
                };
                return null;
            }
        };

        /// A frame repainting everything.
        pub fn invalidate(self: *Client) void {
            self.damage = .whole;
            self.app.dirty = true;
        }

        pub fn invalidateTitlebar(self: *Client) void {
            self.damage.add(.{ .x = 0, .y = 0, .w = self.app.w, .h = self.titlebarHeight() });
            self.app.dirty = true;
        }

        pub fn arrangeClose(self: *Client) void {
            self.close_button.kind.button.label = @import("i18n").tr("Close");
            self.close_button.kind.button.owner = self;
            self.close_button.kind.button.on_click = closeClicked;
            const height: f32 = @floatFromInt(self.titlebarHeight());
            ui.arrange.arrange(&self.close_button, @as(f32, @floatFromInt(self.app.w)) - height, 0, height, height);
        }

        fn closeClicked(owner: ?*anyopaque, _: usize) void {
            const self: *Client = @ptrCast(@alignCast(owner.?));
            self.app.requestClose();
        }

        fn registryEvent(registry: *wl.Registry, event: wl.Registry.Event, self: *Client) void {
            switch (event) {
                .global => |global| {
                    const iface = std.mem.span(global.interface);
                    self.cursor.bind(registry, global.name, iface, global.version);
                    if (has_inspection) self.inspection.bind(registry, global.name, iface, global.version);
                    if (has_tabs) self.tabs.bind(registry, global.name, iface, global.version);
                    if (has_bell and std.mem.eql(u8, iface, "xdg_system_bell_v1")) self.system_bell = registry.bind(global.name, xdg.SystemBellV1, 1) catch null;
                    if (std.mem.eql(u8, iface, "wl_compositor")) {
                        self.compositor = registry.bind(global.name, wl.Compositor, @min(global.version, 5)) catch null;
                    } else if (std.mem.eql(u8, iface, "wl_shm")) {
                        self.shm = registry.bind(global.name, wl.Shm, 1) catch null;
                    } else if (std.mem.eql(u8, iface, "wl_output")) {
                        self.outputs.add(registry, global.name, global.version);
                    } else if (std.mem.eql(u8, iface, "zxdg_output_manager_v1")) {
                        self.outputs.setManager(registry, global.name, global.version);
                    } else if (std.mem.eql(u8, iface, "wl_seat") and self.seat == null) {
                        self.seat = registry.bind(global.name, wl.Seat, @min(global.version, 7)) catch null;
                        if (self.seat) |seat| seat.setListener(*Client, seatEvent, self);
                    } else if (std.mem.eql(u8, iface, "wp_viewporter")) {
                        self.viewporter = registry.bind(global.name, wp.Viewporter, 1) catch null;
                    } else if (std.mem.eql(u8, iface, "wp_fractional_scale_manager_v1")) {
                        self.fractional_manager = registry.bind(global.name, wp.FractionalScaleManagerV1, 1) catch null;
                    } else if (std.mem.eql(u8, iface, "xdg_activation_v1")) {
                        self.activation = registry.bind(global.name, xdg.ActivationV1, 1) catch null;
                    } else if (@hasDecl(App, "inhibitShortcuts") and std.mem.eql(u8, iface, "zwp_keyboard_shortcuts_inhibit_manager_v1")) {
                        self.inhibit_manager = registry.bind(global.name, zwp.KeyboardShortcutsInhibitManagerV1, 1) catch null;
                    } else if (std.mem.eql(u8, iface, "xdg_wm_base")) {
                        self.wm_base = registry.bind(global.name, xdg.WmBase, @min(global.version, 6)) catch null;
                        if (self.wm_base) |wm_base| wm_base.setListener(*Client, wmBaseEvent, self);
                    } else if (std.mem.eql(u8, iface, "zxdg_decoration_manager_v1")) {
                        self.decoration_manager = registry.bind(global.name, zxdg.DecorationManagerV1, 1) catch null;
                    } else if (has_clipboard and std.mem.eql(u8, iface, "wl_data_device_manager")) {
                        if (!self.owned_app) self.selections.clipboard.bind(registry, global.name, global.version);
                    } else if (has_primary and std.mem.eql(u8, iface, "zwp_primary_selection_device_manager_v1")) {
                        if (!self.owned_app) self.selections.primary.bind(registry, global.name, global.version);
                    } else if (has_text_input and std.mem.eql(u8, iface, "zwp_text_input_manager_v3")) {
                        self.text_input.bind(registry, global.name);
                    }
                },
                .global_remove => |ev| self.outputs.remove(ev.name),
            }
        }

        fn fractionalEvent(_: *wp.FractionalScaleV1, event: wp.FractionalScaleV1.Event, self: *Client) void {
            if (event == .preferred_scale and event.preferred_scale.scale > 0) {
                self.preferred_density = std.math.clamp(@as(f64, @floatFromInt(event.preferred_scale.scale)) / 120, 0.5, 4);
                self.recomputeScale();
            }
        }

        fn wmBaseEvent(_: *xdg.WmBase, event: xdg.WmBase.Event, self: *Client) void {
            switch (event) {
                .ping => |ev| {
                    if (self.wm_base) |wm_base| wm_base.pong(ev.serial);
                },
            }
        }

        // The window may span outputs at different scales; draw at the
        // largest, or at the fractional-scale preference when a viewport
        // can present it.
        fn recomputeScale(self: *Client) void {
            const now = self.outputs.current();
            const new_scale = now.scale;
            var new_density = now.density;
            if (self.viewport != null) new_density = self.preferred_density orelse new_density;
            if (new_scale != self.scale or new_density != self.density) {
                self.scale = new_scale;
                self.density = new_density;
                self.app.scale = new_scale;
                self.app.density = new_density;
                self.invalidate();
            }
        }

        fn surfaceEvent(_: *wl.Surface, event: wl.Surface.Event, self: *Client) void {
            switch (event) {
                .enter => |ev| {
                    if (ev.output) |out| self.outputs.enter(out);
                    self.invalidate();
                },
                .leave => |ev| if (ev.output) |out| self.outputs.leave(out),
            }
        }

        fn seatEvent(seat: *wl.Seat, event: wl.Seat.Event, self: *Client) void {
            switch (event) {
                .capabilities => |ev| {
                    if (ev.capabilities.pointer and self.pointer == null) {
                        self.pointer = seat.getPointer() catch null;
                        if (self.pointer) |pointer| pointer.setListener(*Client, pointerEvent, self);
                    }
                    if (!ev.capabilities.pointer) {
                        self.cursor.clearPointer();
                        if (self.pointer) |pointer| pointer.release();
                        self.pointer = null;
                        self.app.cancelDrag();
                    }
                    if (ev.capabilities.keyboard and self.keyboard == null) {
                        self.keyboard = seat.getKeyboard() catch null;
                        if (self.keyboard) |k| k.setListener(*Client, keyboardEvent, self);
                    }
                    if (!ev.capabilities.keyboard) {
                        if (@hasDecl(App, "interruptAxisGesture")) self.app.interruptAxisGesture();
                        if (self.keyboard) |k| k.release();
                        self.keyboard = null;
                    }
                },
                else => {},
            }
        }

        fn xdgSurfaceEvent(xdg_surf: *xdg.Surface, event: xdg.Surface.Event, self: *Client) void {
            switch (event) {
                .configure => |ev| {
                    xdg_surf.ackConfigure(ev.serial);
                    self.configured = true;
                    self.invalidate();
                },
            }
        }

        // Whether this window must draw its own titlebar: either the compositor
        // never advertised zxdg_decoration_manager_v1 (no configure event will
        // ever arrive, so self-decorate unconditionally), or it did negotiate a
        // mode and that mode isn't server_side. Per the xdg-decoration spec, a
        // mode that hasn't been negotiated yet is assumed to be client_side.
        fn wantsCsd(self: *const Client) bool {
            return self.decoration_mode.wantsCsd();
        }

        pub fn titlebarHeight(self: *const Client) i32 {
            return ui.decoration_policy.headerHeight(self.decoration_mode, false);
        }

        pub fn serverTabs(self: *const Client) bool {
            return self.decoration_mode.serverTabs(self.tabs.strip != null, !self.fullscreen);
        }

        fn updateTitlebarTabs(self: *Client) void {
            if (has_header_tabs) {
                if (self.serverTabs()) self.app.setTitlebarTabs(true, 0);
            } else if (has_tabs) self.app.setTitlebarTabs(self.serverTabs());
            // A client header keeps the previous content placement until the
            // replacement frame really paints, even across a configure.
        }

        fn decorationEvent(_: *zxdg.ToplevelDecorationV1, event: zxdg.ToplevelDecorationV1.Event, self: *Client) void {
            switch (event) {
                .configure => |ev| {
                    self.decoration_mode = @import("ui").decoration_policy.Mode.negotiated(ev.mode);
                    self.updateTitlebarTabs();
                    self.invalidate();
                },
            }
        }

        fn xdgToplevelEvent(_: *xdg.Toplevel, event: xdg.Toplevel.Event, self: *Client) void {
            switch (event) {
                .configure => |ev| {
                    var suspended = false;
                    var placed = false;
                    if (has_tabs) self.fullscreen = false;
                    for (ev.states.slice(u32)) |state| {
                        if (state == @backingInt(xdg.Toplevel.State.suspended)) suspended = true;
                        if (state >= @backingInt(xdg.Toplevel.State.tiled_left) and state <= @backingInt(xdg.Toplevel.State.tiled_bottom) or
                            state == @backingInt(xdg.Toplevel.State.maximized) or state == @backingInt(xdg.Toplevel.State.fullscreen)) placed = true;
                        if (has_tabs and state == @backingInt(xdg.Toplevel.State.fullscreen)) self.fullscreen = true;
                    }
                    self.updateTitlebarTabs();
                    const tbh = self.titlebarHeight();
                    const options = self.options;
                    if (ev.width > 0 and ev.height > 0) {
                        self.app.resize(ev.width, @max(1, ev.height - tbh));
                    } else if (!self.configured) {
                        var width: i32 = options.default_width;
                        var height: i32 = options.default_height;
                        const output = self.outputs.firstLogicalSize();
                        if (output.w > 0) width = std.math.clamp(output.w - options.output_margin[0], options.min_width, @max(options.min_width, options.default_width));
                        if (output.h > 0) height = std.math.clamp(output.h - options.output_margin[1], options.min_height, @max(options.min_height, options.default_height));
                        self.app.resize(width, height);
                    }
                    if (@hasField(App, "placed")) self.app.placed = placed;
                    self.app.setSuspended(suspended);
                    self.sendMinimumSize();
                    self.invalidate();
                },
                .close => {
                    self.app.requestClose();
                },
                .configure_bounds, .wm_capabilities => {},
            }
        }

        fn pointerEvent(_: *wl.Pointer, event: wl.Pointer.Event, self: *Client) void {
            switch (event) {
                .enter => |ev| {
                    if (!self.configured or ev.surface != self.surface) return;
                    self.cursor.entered(ev.serial);
                    self.input_serial = ev.serial;
                    self.inside = true;
                    self.handlePointerMotion(ev.surface_x.toDouble(), ev.surface_y.toDouble());
                },
                .leave => |ev| {
                    if (!self.configured or ev.surface != self.surface) return;
                    self.cursor.reset();
                    self.inside = false;
                    self.app.cancelDrag();
                    if (has_header_tabs) {
                        _ = self.chrome_primary.release();
                        header_tabs.motion(self, null);
                    }
                    if (@hasDecl(App, "pointerLeave")) self.app.pointerLeave();
                },
                .motion => |ev| {
                    if (!self.inside) return;
                    self.handlePointerMotion(ev.surface_x.toDouble(), ev.surface_y.toDouble());
                },
                .button => |ev| {
                    if (!self.inside) return;
                    self.input_serial = ev.serial;
                    // The optional observer also sees chrome-owned clicks.
                    if (@hasDecl(App, "interruptAxisGesture")) self.app.interruptAxisGesture();
                    if (@hasDecl(App, "setActionSerial")) self.app.setActionSerial(ev.serial);
                    self.handlePointerButton(ev.button, ev.state == .pressed);
                    if (@hasDecl(App, "setActionSerial")) self.app.setActionSerial(0);
                    self.syncClipboard();
                    if (has_primary) self.syncPrimary();
                },
                .axis => |ev| if (@hasDecl(App, "handleAxis")) {
                    if (!self.inside) return;
                    const value = ev.value.toDouble();
                    if (@hasDecl(App, "handleAxisTime")) self.app.handleAxisTime(ev.time);
                    if (has_header_tabs and header_tabs.scroll(self, self.pointer_x, self.pointer_y, if (ev.axis == .vertical_scroll) value else 0)) return;
                    if (ev.axis == .vertical_scroll) self.app.handleAxis(0, value) else self.app.handleAxis(value, 0);
                },
                .axis_source => |ev| if (@hasDecl(App, "handleAxisSource")) {
                    if (self.inside) self.app.handleAxisSource(ev.axis_source);
                },
                .axis_stop => |ev| if (@hasDecl(App, "handleAxisStop")) {
                    if (self.inside) {
                        if (@hasDecl(App, "handleAxisTime")) self.app.handleAxisTime(ev.time);
                        self.app.handleAxisStop(ev.axis == .horizontal_scroll);
                    }
                },
                .frame => if (@hasDecl(App, "handleAxisFrame")) {
                    if (self.inside) self.app.handleAxisFrame();
                },
                else => {},
            }
        }

        // Only the CSD titlebar and its resize border are handled here; anything
        // below is forwarded to the App with the titlebar height subtracted so
        // its content-area layout stays oblivious to decorations.
        pub fn updateCursor(self: *Client) void {
            if (self.wantsCsd()) {
                const tbh: f64 = @floatFromInt(self.titlebarHeight());
                if (ClientCursor.edgeAt(self.pointer_x, self.pointer_y, @floatFromInt(self.app.w), @as(f64, @floatFromInt(self.app.h)) + tbh)) |edge| {
                    self.setCursor(ClientCursor.nameForEdge(edge));
                    return;
                }
                if (self.pointer_y < tbh) {
                    self.setCursor("default");
                    return;
                }
            }
            self.setCursor(self.app.cursorName());
        }

        fn handlePointerMotion(self: *Client, x: f64, y: f64) void {
            self.pointer_x = x;
            self.pointer_y = y;
            const tbh: f64 = @floatFromInt(self.titlebarHeight());
            if (tbh > 0) {
                self.arrangeClose();
                self.chrome_input.pointerMotion(&self.close_button, @floatCast(x), @floatCast(y));
            }
            if (has_header_tabs) header_tabs.motion(self, .{ x, y });
            self.app.handleMotion(x, y - tbh);
            self.updateCursor();
            if (tbh > 0 and y < tbh) self.invalidateTitlebar();
        }

        fn handlePointerButton(self: *Client, button: u32, pressed: bool) void {
            if (button == 0x110 and !pressed and self.chrome_input.pressed != null) {
                if (has_header_tabs) _ = self.chrome_primary.release();
                self.chrome_input.pointerButtonUp(&self.close_button, @floatCast(self.pointer_x), @floatCast(self.pointer_y));
                self.invalidateTitlebar();
                return;
            }
            if (has_header_tabs and button == 0x110 and !pressed and self.chrome_primary.release()) return;
            if (has_header_tabs and button == 0x110 and pressed and !self.wantsCsd() and header_tabs.press(self, self.pointer_x, self.pointer_y)) {
                self.chrome_primary.claim();
                return;
            }
            if (button == 0x110 and pressed and self.wantsCsd()) {
                const tbh_f: f64 = @floatFromInt(self.titlebarHeight());
                const w_f: f64 = @floatFromInt(self.app.w);
                const h_f: f64 = @as(f64, @floatFromInt(self.app.h)) + tbh_f;
                if (ClientCursor.edgeAt(self.pointer_x, self.pointer_y, w_f, h_f)) |edge| {
                    if (has_header_tabs) self.chrome_primary.claim();
                    if (self.seat) |seat| self.xdg_toplevel.resize(seat, self.input_serial, edge);
                    return;
                }
                if (self.pointer_y < tbh_f) {
                    if (has_header_tabs) {
                        self.chrome_primary.claim();
                        if (header_tabs.press(self, self.pointer_x, self.pointer_y)) return;
                    }
                    self.handleTitlebarClick();
                    return;
                }
            }
            self.app.handleButton(button, pressed);
            self.handlePointerMotion(self.pointer_x, self.pointer_y);
        }

        fn handleTitlebarClick(self: *Client) void {
            self.arrangeClose();
            self.chrome_input.pointerButtonDown(&self.close_button, @floatCast(self.pointer_x), @floatCast(self.pointer_y));
            if (self.chrome_input.pressed != null) return;
            if (self.seat) |seat| self.xdg_toplevel.move(seat, self.input_serial);
        }

        const keyboard_group = @import("window_keyboard.zig").Keyboard(Client);
        pub const deliverKey = keyboard_group.deliverKey;
        pub const appRepeats = keyboard_group.appRepeats;
        pub const repeatDue = keyboard_group.repeatDue;
        pub const keyboardEvent = keyboard_group.keyboardEvent;

        pub const header_tabs = @import("window_header_tabs.zig").HeaderTabs(Client);
        const render_group = @import("window_render.zig").Render(Client);
        pub const requestAnimationFrame = render_group.requestAnimationFrame;
        pub const frameDone = render_group.frameDone;
        pub const wantsFrame = render_group.wantsFrame;
        pub const render = render_group.render;
        pub const renderTitlebar = render_group.renderTitlebar;

        fn setCursor(self: *Client, name: [*:0]const u8) void {
            if (!self.inside) return;
            if (self.pointer) |pointer| self.cursor.show(pointer, name);
        }

        /// Resends the App's title when it changed; a drawn titlebar repaints.
        fn fileDropTarget(owner: *anyopaque, x: f64, y: f64) ?u64 {
            const self: *Client = @ptrCast(@alignCast(owner));
            return self.app.fileDropTarget(x, y - @as(f64, @floatFromInt(self.titlebarHeight())));
        }

        fn receiveFileDrop(owner: *anyopaque, token: u64, bytes: []const u8) bool {
            const self: *Client = @ptrCast(@alignCast(owner));
            return self.app.receiveFileDrop(token, bytes);
        }

        pub fn syncTitle(self: *Client) void {
            const title = std.mem.span(self.app.getTitle());
            if (self.title) |old| if (std.mem.eql(u8, old, title)) return;
            const copy = a.dupeSentinel(u8, title, 0) catch return;
            if (self.title) |old| a.free(old);
            self.title = copy;
            self.xdg_toplevel.setTitle(copy);
            if (self.wantsCsd()) self.invalidateTitlebar();
        }

        /// Follows what the App asks of the compositor besides drawing.
        fn sendMinimumSize(self: *Client) void {
            const size: [2]i32 = if (@hasDecl(App, "minimumSize")) self.app.minimumSize() else .{ self.options.min_width, self.options.min_height };
            self.minimum_sent = size;
            self.minimum_header_sent = self.titlebarHeight();
            self.xdg_toplevel.setMinSize(size[0], size[1] + self.minimum_header_sent);
        }

        pub fn syncRequests(self: *Client) void {
            const desired_minimum: [2]i32 = if (@hasDecl(App, "minimumSize")) self.app.minimumSize() else .{ self.options.min_width, self.options.min_height };
            if (!std.meta.eql(self.minimum_sent, desired_minimum) or self.minimum_header_sent != self.titlebarHeight()) {
                self.sendMinimumSize();
                self.surface.commit();
            }
            if (@hasDecl(App, "inhibitShortcuts")) {
                const wanted = self.app.inhibitShortcuts();
                if (self.inhibitor) |inhibitor| {
                    if (!wanted) {
                        inhibitor.destroy();
                        self.inhibitor = null;
                    }
                } else if (wanted) {
                    if (self.inhibit_manager) |manager| if (self.seat) |seat| {
                        self.inhibitor = manager.inhibitShortcuts(self.surface, seat) catch null;
                    };
                }
            }
            if (@hasDecl(App, "takeActivationToken")) {
                if (self.app.takeActivationToken()) |token| if (self.activation) |activation| activation.activate(token, self.surface);
            }
        }

        /// Publishes a bumped clipboard revision and starts a requested paste.
        pub fn syncClipboard(self: *Client) void {
            if (!has_clipboard) return;
            if (self.app.clipboard_revision != self.clipboard_revision) {
                self.clipboard_revision = self.app.clipboard_revision;
                self.selections.clipboard.publish(self.app.clipboardText(), self.input_serial) catch {};
            }
            if (self.app.paste_requested) {
                self.app.paste_requested = false;
                self.selections.paste_target = self;
                if (self.selections.clipboard.paste() catch null) |own| self.app.pasteText(own);
            }
        }

        fn syncPrimary(self: *Client) void {
            if (self.app.primary_copy_requested) {
                self.app.primary_copy_requested = false;
                if (self.app.primarySelectionText(a)) |bytes| {
                    defer a.free(bytes);
                    if (bytes.len != 0) {
                        self.selections.primary.publish(bytes, self.input_serial) catch {};
                    } else self.selections.primary.clear(self.input_serial);
                } else |_| {}
            }
            if (self.app.primary_paste_requested) {
                self.app.primary_paste_requested = false;
                self.selections.primary_target = self;
                if (self.selections.primary.paste() catch null) |own| self.app.pastePrimary(own);
            }
        }

        pub fn cancelPrimaryPaste(self: *Client) void {
            if (has_primary and self.selections.primary_target == self) {
                self.selections.primary.cancelPaste();
                self.selections.primary_target = null;
            }
        }

        /// Whether a closing window may be destroyed now. An App that hands focus
        /// back (`returnFocusAppId`) stays up until the compositor answers.
        pub fn readyToClose(self: *Client) bool {
            if (!has_return_focus) return true;
            if (self.return_done) return true;
            if (self.return_token != null) return false;
            const app_id = self.app.returnFocusAppId() orelse return true;
            const activation = self.activation orelse return true;
            const token = activation.getActivationToken() catch return true;
            token.setListener(*Client, returnTokenEvent, self);
            token.setSurface(self.surface);
            if (self.seat) |seat| token.setSerial(self.input_serial, seat);
            token.setAppId(app_id);
            token.commit();
            self.return_token = token;
            return false;
        }

        fn returnTokenEvent(_: *xdg.ActivationTokenV1, event: xdg.ActivationTokenV1.Event, self: *Client) void {
            if (!has_return_focus) return;
            if (event != .done) return;
            self.app.returnFocusToken(std.mem.span(event.done.token));
            self.return_done = true;
        }

        fn deinit(self: *Client) void {
            if (self.registry) |registry| registry.destroy();
            self.buffers.deinit();
            self.compose.deinit();
            if (self.frame_callback) |callback| callback.destroy();
            if (self.title) |title| a.free(title);
            if (self.system_bell) |bell| bell.destroy();
            if (has_text_input) self.text_input.deinit();
            if (has_tabs) self.tabs.deinit();
            if (has_inspection) self.inspection.deinit();
            self.outputs.deinit();
            if (self.xkb_state) |state| c.xkb_state_unref(state);
            if (self.xkb_context) |context| c.xkb_context_unref(context);
            self.cursor.deinit();
            if (self.pointer) |pointer| pointer.release();
            if (self.keyboard) |keyboard| keyboard.release();
            if (self.seat) |seat| seat.release();
            if (self.fractional_manager) |manager| manager.destroy();
            if (self.viewporter) |manager| manager.destroy();
            if (self.decoration_manager) |manager| manager.destroy();
            if (self.wm_base) |wm_base| wm_base.destroy();
            if (self.activation) |activation| activation.destroy();
            if (self.shm) |shm| shm.destroy();
            if (self.compositor) |compositor| compositor.destroy();
        }

        pub fn run(app: *App, init: std.process.Init, options: Options) !void {
            return @import("window_loop.zig").run(App, Client, app, init, options);
        }

        fn onInspection(ctx: *anyopaque, serial: u32, offset: u32, count: u32) void {
            const self: *Client = @ptrCast(@alignCast(ctx));
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const allocator = arena.allocator();
            const snapshot = self.app.inspectionSnapshot(allocator, self.titlebarHeight(), offset, count) catch return;
            _ = self.inspection.answer(serial, &snapshot, allocator);
        }

        pub fn create(display: *wl.Display, app: *App, options: Options, locale: []const u8, selections: *Selections, owned_app: bool) !*Client {
            const self = try a.create(Client);
            errdefer a.destroy(self);
            self.* = .{ .options = options, .app = app, .locale = locale, .selections = selections, .owned_app = owned_app };
            self.outputs.onChange(*Client, self, recomputeScale);
            self.buffers.name = options.app_id;
            errdefer self.deinit();

            const registry = try display.getRegistry();
            self.registry = registry;
            registry.setListener(*Client, registryEvent, self);

            if (display.roundtrip() != .SUCCESS) return error.DisplayFailed;
            if (self.compositor == null or self.shm == null or self.wm_base == null) {
                return error.MissingWaylandGlobals;
            }
            self.buffers.shm = self.shm.?;
            // Logical output sizes, for the first window size.
            if (self.outputs.manager != null and display.roundtrip() != .SUCCESS) return error.DisplayFailed;

            self.surface = try self.compositor.?.createSurface();
            errdefer self.surface.destroy();
            self.surface.setListener(*Client, surfaceEvent, self);
            if (has_inspection) self.inspection.attach(self.surface, self, onInspection);
            errdefer if (has_inspection) self.inspection.deinit();

            try self.cursor.createFallback(self.compositor.?, self.shm.?);

            if (self.viewporter) |manager| self.viewport = try manager.getViewport(self.surface);
            errdefer if (self.viewport) |viewport| viewport.destroy();
            if (self.fractional_manager) |manager| {
                self.fractional = try manager.getFractionalScale(self.surface);
                self.fractional.?.setListener(*Client, fractionalEvent, self);
            }
            errdefer if (self.fractional) |fractional| fractional.destroy();

            self.xdg_surface = try self.wm_base.?.getXdgSurface(self.surface);
            errdefer self.xdg_surface.destroy();
            self.xdg_surface.setListener(*Client, xdgSurfaceEvent, self);

            self.xdg_toplevel = try self.xdg_surface.getToplevel();
            errdefer self.xdg_toplevel.destroy();
            self.xdg_toplevel.setListener(*Client, xdgToplevelEvent, self);
            if (has_tabs) self.tabs.attach(self.surface, self.app.titlebarTabHandler());

            self.xdg_toplevel.setAppId(options.app_id);
            self.syncTitle();
            if (self.seat) |seat| {
                if (!owned_app) {
                    if (has_file_drop) selections.clipboard.drop_router = .{
                        .owner = selections,
                        .handlerFor = Selections.dropHandlerFor,
                    };
                    selections.clipboard.setup(seat);
                    if (has_primary) selections.primary.setup(seat);
                }
                if (has_text_input) self.text_input.setup(app, seat, self.surface);
            }
            // Real min size is set from xdgToplevelEvent once the decoration mode
            // (and thus titlebar height) is known; this is just a safe pre-configure
            // default sized for the worst case (self-decorated).
            self.xdg_toplevel.setMinSize(options.min_width, options.min_height + csdTitlebarHeight());

            // Prefer server-side decorations; the compositor may still tell us via
            // decorationEvent to self-decorate (e.g. it has no SSD implementation),
            // and if zxdg_decoration_manager_v1 isn't advertised at all we already
            // default to self-decorating (see wantsCsd).
            if (options.server_decorations) if (self.decoration_manager) |mgr| {
                self.decoration = mgr.getToplevelDecoration(self.xdg_toplevel) catch null;
                if (self.decoration) |dec| {
                    dec.setListener(*Client, decorationEvent, self);
                    dec.setMode(.server_side);
                }
            };

            self.surface.commit();
            return self;
        }

        pub fn destroy(self: *Client) void {
            if (self.selections.paste_target == self) {
                self.selections.clipboard.cancelPaste();
                self.selections.paste_target = null;
            }
            self.cancelPrimaryPaste();
            if (self.return_token) |token| token.destroy();
            if (has_file_drop) self.selections.clipboard.cancelDropFor(self);
            if (self.decoration) |decoration| decoration.destroy();
            self.xdg_toplevel.destroy();
            self.xdg_surface.destroy();
            if (self.fractional) |fractional| fractional.destroy();
            if (self.viewport) |viewport| viewport.destroy();
            if (has_inspection) self.inspection.deinit();
            self.surface.destroy();
            self.deinit();
            if ((@hasDecl(App, "initDetached") or @hasDecl(App, "takeNewWindow")) and self.owned_app) {
                self.app.deinit();
                a.destroy(self.app);
            }
            a.destroy(self);
        }
    };
}
