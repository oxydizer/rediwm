//! Clint's login screen, a program of its own. It draws the screen of the
//! classic greeter and talks to rediwm-dm, which alone decides who gets in.
//!
//! It is not a desktop: no Wayland socket, so no client can ever connect, and
//! no IPC, X11, tray, notifications, activation or launching. The display and
//! seat code is Clint's, whose built-in lock covers every display before the
//! first frame. Nothing here can lift that cover: an accepted login ends the
//! program.
//!
//! Not installed, and rediwm-dm does not start it yet.
const std = @import("std");
const c = @import("c");
const gfx = @import("c_gfx");
const native = @import("c_native");
const ui = @import("ui");
const config = @import("config");
const i18n = @import("i18n");
const wl = @import("wayland").server.wl;
const greeter_mod = @import("session/greeter.zig");
const Login = @import("session/native_login.zig");
const native_session = @import("native_session.zig");
const hdr_login = @import("output/hdr_login.zig");
const display_identity = @import("session/display_identity.zig");
const a = std.heap.c_allocator;
const dm_test = @import("greeter_options").dm_test;
const max_displays = 16; // As in the display code.
pub const gpa = @import("memory").gpa;

comptime {
    _ = @import("native_headless.zig").frame_time_ms;
    _ = @import("native_nested.zig").native_activation_token;
    _ = @import("native_direct_input.zig");
    _ = @import("native_direct_pointer.zig");
    _ = @import("native_direct_touch.zig");
    _ = @import("native_kms_modules.zig");
    _ = @import("native_kms.zig");
}

/// PAM's own file has this for the lock. The greeter must not link PAM.
export fn rediwm_secret_clear(bytes: [*]u8, length: usize) void {
    std.crypto.secureZero(u8, bytes[0..length]);
}

pub export fn native_hdr_limits(_: [*]const u8, _: usize, _: *native.struct_hdr_limits) bool {
    return false;
}

const Screen = struct {
    io: std.Io,
    env: std.process.Environ,
    preferences: ?config.loader.Config = null,
    server: *anyopaque = undefined,
    login: ?*Login = null,
    greeter: ?*greeter_mod.Greeter = null,
    wake: c_int = -1,
    displays: [max_displays]Display = undefined,
    display_count: usize = 0,
    displays_timer: ?*wl.EventSource = null,
    xkb_context: ?*gfx.xkb_context = null,
    xkb_state: ?*gfx.xkb_state = null,
    /// What rediwm-dm may be told (`reportReady`).
    covered: bool = false,
    shown: bool = false,
    input: u32 = 0,

    /// A connected display and the mode and scale that the shown account's
    /// session had on it.
    const Display = struct {
        name: [48:0]u8 = @splat(0),
        account: ?hdr_login.LoginOutput = null,
    };

    fn from(context: ?*anyopaque) *Screen {
        return @ptrCast(@alignCast(context.?));
    }

    // The displays start in the mode of the account that is shown first.
    fn prepare(context: ?*anyopaque, loop: ?*anyopaque, server: ?*anyopaque) callconv(.c) bool {
        const self = from(context);
        self.server = server.?;
        self.begin(@ptrCast(@alignCast(loop.?))) catch |err| {
            std.log.err("cannot start the login screen: {t}", .{err});
            return false;
        };
        return true;
    }

    fn start(context: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        return from(context).wake;
    }

    fn begin(self: *Screen, loop: *wl.EventLoop) !void {
        // The server's loop also watches a wake descriptor of its desktop.
        self.wake = @import("platform").wake.create() orelse return error.NoWake;
        self.xkb_context = gfx.xkb_context_new(gfx.XKB_CONTEXT_NO_FLAGS) orelse return error.NoKeyboardMap;
        const greeter = try greeter_mod.Greeter.create(self.io, loop, self.env);
        self.greeter = greeter;
        // Before anyone can type.
        if (!greeter.pending_locked) return error.SecretStorageUnavailable;
        greeter.lockOutbox() catch return error.SecretStorageUnavailable;
        if (greeter.client == null) return error.NoLoginService;
        self.displays_timer = try loop.addTimer(*Screen, applyDisplays, self);
        self.login = try Login.create(.{
            .greeter = greeter,
            .io = self.io,
            .locale = ui.compose.localeFromEnviron(self.env),
            .clock_24h = if (self.preferences) |*prefs| prefs.region.clock_24h else (config.loader.RegionConfig{}).clock_24h,
            .loop = loop,
            .owner = self,
            .changed = changed,
            .outputs_changed = outputsChanged,
            .quiet = quiet,
            .leave = leave,
        });
    }

    fn stop(context: ?*anyopaque) callconv(.c) void {
        const self = from(context);
        if (self.login) |login| login.destroy();
        self.login = null;
        if (self.greeter) |greeter| greeter.destroy();
        self.greeter = null;
        if (self.displays_timer) |timer| timer.remove();
        self.displays_timer = null;
        if (self.xkb_state) |state| gfx.xkb_state_unref(state);
        self.xkb_state = null;
        if (self.xkb_context) |context_| gfx.xkb_context_unref(context_);
        self.xkb_context = null;
        if (self.wake >= 0) _ = c.close(self.wake);
        self.wake = -1;
    }

    fn changed(owner: *anyopaque) void {
        native.desktop_guard_changed(from(owner).server);
    }

    fn quiet(owner: *anyopaque) void {
        native.desktop_guard_present(from(owner).server);
    }

    // The displays take the keyboard down with them, which this is called from.
    fn outputsChanged(owner: *anyopaque) void {
        from(owner).displays_timer.?.timerUpdate(1) catch {};
    }

    fn applyDisplays(self: *Screen) c_int {
        const login = self.login orelse return 0;
        // Never under a sign-in. If it succeeds, its session decides.
        if (self.greeter.?.phase != .idle) {
            self.displays_timer.?.timerUpdate(200) catch {};
            return 0;
        }
        login.adjusting = true;
        defer login.adjusting = false;
        // As at login: a refused mode gives way to another one.
        while (native.desktop_outputs_restore(self.server) == native.OUTPUTS_REFUSED) {
            if (login.dropOutputs()) continue;
            native.desktop_session_failed(self.server);
            break;
        }
        return 0;
    }

    fn retreat(context: ?*anyopaque) callconv(.c) bool {
        const login = from(context).login orelse return false;
        if (!login.dropOutputs()) return false;
        std.log.warn("the account's display settings do not work here", .{});
        return true;
    }

    // The classic rule (`output/modes.zig`): the same monitor on the same
    // connector, and only a mode that it offers.
    fn monitorFound(context: ?*anyopaque, name: [*c]const u8, edid: [*c]const u8, edid_size: usize, modes: [*c]const native.struct_desktop_output_mode, mode_count: u32) callconv(.c) void {
        const self = from(context);
        const known = std.mem.span(name);
        const known_display = self.find(known) orelse new: {
            // Names are few, but a dock can bring others.
            if (self.display_count == self.displays.len) self.display_count = 0;
            self.display_count += 1;
            const added = &self.displays[self.display_count - 1];
            added.* = .{};
            const length = @min(known.len, added.name.len);
            @memcpy(added.name[0..length], known[0..length]);
            break :new added;
        };
        known_display.account = null;
        const login = self.login orelse return;
        const published = login.outputs() orelse return;
        if (edid == null) return;
        const monitor = display_identity.identity(edid[0..edid_size]) orelse return;
        const entry = hdr_login.monitorSetting(published, known, monitor) orelse return;
        if (entry.scale == null) return;
        for (modes[0..mode_count]) |mode| {
            if (mode.width == entry.width and mode.height == entry.height and mode.refresh_mhz == entry.refresh_mhz) {
                known_display.account = entry;
                known_display.account.?.name = ""; // Borrowed.
            }
        }
    }

    fn find(self: *Screen, name: []const u8) ?*Display {
        for (self.displays[0..self.display_count]) |*entry| if (std.mem.eql(u8, std.mem.sliceTo(&entry.name, 0), name)) return entry;
        return null;
    }

    fn accountDisplay(self: *Screen, name: [*c]const u8) ?hdr_login.LoginOutput {
        const entry = self.find(std.mem.span(name)) orelse return null;
        // Dropped since then (`retreat`), or another account's.
        return if (self.login != null and self.login.?.outputs() != null) entry.account else null;
    }

    fn leave(owner: *anyopaque) void {
        native.desktop_session_quit(from(owner).server);
    }

    // Every display shows the cover, or its latest picture that matters.
    fn coverShown(context: ?*anyopaque) callconv(.c) void {
        const self = from(context);
        self.covered = true;
        if (self.login) |login| login.shown();
        self.reportReady();
    }

    fn monitorsShown(context: ?*anyopaque, shown: bool) callconv(.c) void {
        const self = from(context);
        self.shown = shown;
        self.reportReady();
    }

    fn inputPresent(context: ?*anyopaque, capabilities: u32) callconv(.c) void {
        const self = from(context);
        self.input = capabilities;
        self.reportReady();
    }

    /// The classic rule (`session/greeter_ready.zig`), as events only: the
    /// login screen is on all displays that are on, and it can be used.
    ///
    /// Only in the build for the private test (`native-greeter-dm-test`). The
    /// real service would end the boot splash or the last session on `ready`,
    /// which is not this program's to do yet.
    fn reportReady(self: *Screen) void {
        if (dm_test) self.reportReadyInTest();
    }

    fn reportReadyInTest(self: *Screen) void {
        const greeter = self.greeter orelse return;
        const needed: u32 = @bitCast(wl.Seat.Capability{ .keyboard = true, .pointer = greeter.ready_pointer_required });
        if (self.login == null or !self.covered or !self.shown or self.xkb_state == null or self.input & needed != needed) return;
        if (greeter.ready_sent or !testService(self.io, greeter.client orelse return)) return;
        greeter.reportReady();
    }

    fn paint(context: ?*anyopaque, pixels: [*c]u32, width: c_int, height: c_int, scale: f32) callconv(.c) bool {
        const login = from(context).login orelse return false;
        login.paint(pixels[0..@intCast(width * height)], width, height, scale);
        return true;
    }

    fn key(context: ?*anyopaque, code: u32) callconv(.c) void {
        const self = from(context);
        if (code > std.math.maxInt(u32) - 8) return;
        const login = self.login orelse return;
        login.press(self.xkb_state orelse return, code + 8);
    }

    fn keyReleased(context: ?*anyopaque, code: u32) callconv(.c) void {
        if (code > std.math.maxInt(u32) - 8) return;
        if (from(context).login) |login| login.release(code + 8);
    }

    fn repeat(context: ?*anyopaque, rate: c_int, delay: c_int) callconv(.c) void {
        if (from(context).login) |login| login.setRepeat(rate, delay);
    }

    fn click(context: ?*anyopaque, x: f64, y: f64, width: c_int, height: c_int) callconv(.c) void {
        if (from(context).login) |login| login.click(@floatCast(x), @floatCast(y), @floatFromInt(width), @floatFromInt(height));
    }

    // The keyboard is gone: another session is in front, or the device is.
    fn clear(context: ?*anyopaque) callconv(.c) void {
        if (from(context).login) |login| login.abandon();
    }

    fn keymap(context: ?*anyopaque, fd: c_int, size: u32) callconv(.c) void {
        const self = from(context);
        // A held key and the state it repeats with go together.
        if (self.login) |login| login.dropKeys();
        if (self.xkb_state) |state| gfx.xkb_state_unref(state);
        self.xkb_state = null;
        if (size == 0 or fd < 0) return;
        const bytes = c.mmap(null, size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
        if (bytes == c.MAP_FAILED) return;
        defer _ = c.munmap(bytes, size);
        const map = gfx.xkb_keymap_new_from_string(self.xkb_context, @ptrCast(bytes), gfx.XKB_KEYMAP_FORMAT_TEXT_V1, gfx.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return;
        defer gfx.xkb_keymap_unref(map);
        self.xkb_state = gfx.xkb_state_new(map);
    }

    fn modifiers(context: ?*anyopaque, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
        const self = from(context);
        const state = self.xkb_state orelse return;
        _ = gfx.xkb_state_update_mask(state, depressed, latched, locked, 0, 0, group);
        if (self.login) |login| login.modifiers(state);
    }

    fn step(context: ?*anyopaque, _: c_int, _: c_int, _: bool, delay: [*c]c_int) callconv(.c) bool {
        delay.* = if (from(context).login) |login| login.tick() else 0;
        return false;
    }

    fn inputSettings(context: ?*anyopaque, result: [*c]native.struct_input_settings) callconv(.c) bool {
        const self = from(context);
        const input = if (self.preferences) |*prefs| prefs.input else config.loader.InputConfig{};
        const map: *gfx.xkb_keymap = if (self.preferences) |*prefs| if (prefs.keyboard_keymap) |loaded|
            gfx.xkb_keymap_ref(@ptrCast(loaded)) orelse return false
        else
            @ptrCast(config.keymap.compile(a, input) catch return false) else @ptrCast(config.keymap.compile(a, input) catch return false);
        const frame = ui.client_cursor.arrow.frames[0];
        result.* = .{
            .keymap = @ptrCast(map),
            .rate = @intCast(input.key_repeat_rate),
            .delay = @intCast(input.key_repeat_delay),
            .arrow = frame.pixels.ptr,
            .width = @intCast(frame.width),
            .height = @intCast(frame.height),
            .hotspot_x = @intCast(frame.hotspot_x),
            .hotspot_y = @intCast(frame.hotspot_y),
        };
        return true;
    }

    /// The greeter's own configuration, for every device alike.
    fn pointerSettings(context: ?*anyopaque, _: [*c]const u8, touchpad: bool, result: [*c]native.struct_pointer_settings) callconv(.c) void {
        const input = if (from(context).preferences) |*prefs| prefs.input else config.loader.InputConfig{};
        const effective = config.input_device.resolve(input, &.{}, null, touchpad);
        result.* = std.mem.zeroes(native.struct_pointer_settings);
        result.*.speed = effective.pointer_speed;
        result.*.natural_scroll = effective.natural_scroll;
        result.*.left_handed = effective.left_handed;
        result.*.tap = effective.tap_to_click;
    }

    fn output(self: *const Screen, name: [*c]const u8) config.loader.OutputConfig {
        if (self.preferences) |*prefs| for (prefs.outputs) |entry| {
            if (std.mem.eql(u8, entry.name, std.mem.span(name))) return entry;
        };
        return .{};
    }

    /// The account's mode where it has one, else the greeter's own
    /// configuration. Always at a fixed rate and without HDR.
    fn monitorSettings(context: ?*anyopaque, name: [*c]const u8, result: [*c]native.struct_monitor_settings) callconv(.c) void {
        const entry = from(context).output(name);
        result.* = .{
            .width = entry.width orelse 0,
            .height = entry.height orelse 0,
            .refresh_mhz = entry.refresh_mhz orelse 0,
            .primary = entry.primary,
            .transform = switch (entry.transform) {
                inline else => |value| @intCast(@backingInt(@field(wl.Output.Transform, @tagName(value)))),
            },
            .positioned = entry.x != null or entry.y != null,
            .x = entry.x orelse 0,
            .y = entry.y orelse 0,
            .enabled = entry.enabled,
        };
        if (from(context).accountDisplay(name)) |account| {
            result.*.width = account.width;
            result.*.height = account.height;
            result.*.refresh_mhz = account.refresh_mhz;
        }
    }

    fn outputScale(context: ?*anyopaque, name: [*c]const u8, width: c_int, height: c_int, width_mm: c_int, height_mm: c_int) callconv(.c) u32 {
        const account = from(context).accountDisplay(name);
        const chosen = if (account) |entry| if (entry.width == width and entry.height == height) entry.scale else null else null;
        const scale = chosen orelse from(context).output(name).scale orelse @import("output_scale.zig").calculate(width, height, width_mm, height_mm);
        return @intFromFloat(@round(std.math.clamp(scale, 1, 3) * 120));
    }
};

/// Whether the other end is `rediwm-dm --test`, which refuses to run as root.
/// The kernel says who made the connection. One more guard for the test build.
fn testService(io: std.Io, client: @import("session/dm_ipc.zig").Client) bool {
    const peer = @import("platform").peer.of(client.fd) orelse return false;
    if (peer.uid == 0 or peer.uid != std.c.getuid()) return false;
    var name: [40]u8 = undefined;
    var bytes: [4096]u8 = undefined;
    const path = std.fmt.bufPrint(&name, "/proc/{d}/cmdline", .{peer.pid}) catch return false;
    var args = std.mem.splitScalar(u8, std.Io.Dir.cwd().readFile(io, path, &bytes) catch return false, 0);
    if (!std.mem.eql(u8, std.fs.path.basename(args.first()), "rediwm-dm")) return false;
    while (args.next()) |arg| if (std.mem.eql(u8, arg, "--test")) return true;
    return false;
}

/// The rest of what the server asks a desktop. There is none, and the cover
/// keeps clients and pointer away from it.
const Nothing = struct {
    fn announceLock(_: ?*anyopaque, _: bool) callconv(.c) void {}
    fn sessionReady(_: ?*anyopaque) callconv(.c) bool {
        return true;
    }
    fn allowGlobal(_: ?*anyopaque, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8) callconv(.c) bool {
        return false;
    }
    fn pointerInfo(_: ?*anyopaque, _: ?*anyopaque, result: [*c]native.struct_pointer_info) callconv(.c) void {
        result.* = std.mem.zeroes(native.struct_pointer_info);
    }
    fn pointerMultiplier(_: ?*anyopaque, _: f64, _: f64) callconv(.c) f64 {
        return 1;
    }
    fn touchInfo(_: ?*anyopaque, _: ?*anyopaque, result: [*c]native.struct_touch_info) callconv(.c) void {
        result.* = std.mem.zeroes(native.struct_touch_info);
    }
    fn touchOutput(_: ?*anyopaque, _: [*c]const u8, _: [*c]u8, _: usize) callconv(.c) bool {
        return false;
    }
    fn paint(_: ?*anyopaque, _: [*c]u32) callconv(.c) bool {
        return false;
    }
    fn motion(_: ?*anyopaque, _: f64, _: f64, _: bool) callconv(.c) void {}
    fn button(_: ?*anyopaque, _: u32, _: bool) callconv(.c) void {}
    fn windowGap(_: ?*anyopaque) callconv(.c) u32 {
        return 0;
    }
    fn shortcut(_: ?*anyopaque, _: u32) callconv(.c) c_int {
        return native.SHORTCUT_NONE;
    }
    fn key(_: ?*anyopaque, _: u32, _: bool) callconv(.c) void {}
    fn blur(_: ?*anyopaque) callconv(.c) void {}
    fn panelStep(_: ?*anyopaque, _: c_int, _: c_int, _: u64, _: [*c]native.struct_panel_box, _: [*c]c_int) callconv(.c) bool {
        return false;
    }
    fn panelVisibility(_: ?*anyopaque, _: bool) callconv(.c) void {}
    fn menuOpen(_: ?*anyopaque) callconv(.c) bool {
        return false;
    }
    fn panelMotion(_: ?*anyopaque, _: f64, _: f64, _: bool, _: [*c]bool) callconv(.c) bool {
        return false;
    }
};

const callbacks: native.struct_desktop_host = .{
    .xwayland_fd = -1,
    .wm_fd = -1,
    .ready_fd = -1,
    .startup_locked = true,
    .session_ready = Nothing.sessionReady,
    .announce_lock = Nothing.announceLock,
    .guard_key = Screen.key,
    .guard_key_released = Screen.keyReleased,
    .guard_press = Screen.click,
    .guard_every_display = true,
    .guard_paint_physical = Screen.paint,
    .guard_clear = Screen.clear,
    .lock_covered = Screen.coverShown,
    .monitors_shown = Screen.monitorsShown,
    .input_present = Screen.inputPresent,
    .prepare = Screen.prepare,
    .start = Screen.start,
    .stop = Screen.stop,
    .step = Screen.step,
    .allow_global = Nothing.allowGlobal,
    .monitor_settings = Screen.monitorSettings,
    .monitor_found = Screen.monitorFound,
    .monitor_retreat = Screen.retreat,
    .output_scale = Screen.outputScale,
    .input_settings = Screen.inputSettings,
    .pointer_info = Nothing.pointerInfo,
    .pointer_settings = Screen.pointerSettings,
    .pointer_multiplier = Nothing.pointerMultiplier,
    .touch_info = Nothing.touchInfo,
    .touch_output = Nothing.touchOutput,
    .paint = Nothing.paint,
    .motion = Nothing.motion,
    .button = Nothing.button,
    .keymap = Screen.keymap,
    .modifiers = Screen.modifiers,
    .repeat = Screen.repeat,
    .window_gap = Nothing.windowGap,
    .shortcut = Nothing.shortcut,
    .key = Nothing.key,
    .blur = Nothing.blur,
    .panel_step = Nothing.panelStep,
    .panel_visibility = Nothing.panelVisibility,
    .menu_open = Nothing.menuOpen,
    .panel_motion = Nothing.panelMotion,
};

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.vector;
    const env = init.minimal.environ;
    if (args.len != 3 or !std.mem.eql(u8, std.mem.span(args[1]), "--seat-card")) {
        std.debug.print("usage: rediwm-native-greeter --seat-card PATH, with rediwm-dm's connection in REDIWM_GREETER_FD\n", .{});
        return 2;
    }
    if (std.c.getuid() == 0 or std.c.geteuid() == 0 or env.getPosix("REDIWM_GREETER_FD") == null) return 1;
    // Before anything can hold a secret.
    @import("platform").process.denyDumps() catch return 1;
    @import("platform").process.ignoreBrokenPipes();
    var screen: Screen = .{ .io = init.io, .env = env };
    screen.preferences = @import("session/greeter_config.zig").load(a, init.io, env) catch null;
    defer if (screen.preferences) |*prefs| prefs.deinit();
    native_session.applyRegion(env, if (screen.preferences) |*prefs| prefs else null);
    if (screen.preferences) |*prefs| ui.theme.global = prefs.theme;
    ui.text.setFontPreferences(ui.theme.global.font, ui.theme.global.mono_font, ui.theme.global.font_rendering);
    defer {
        ui.compose.flushTable();
        ui.shell_icons.deinit();
        ui.text.deinit();
    }
    var host = callbacks;
    host.context = &screen;
    return @intCast(native.run_kms(-1, args[2], null, &host));
}
