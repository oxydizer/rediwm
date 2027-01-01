//! RediTerm, the terminal (`rediwm-terminal`). `src/rediterm/`.
const std = @import("std");
const App = @import("rediterm/app.zig").App;
const preferences = @import("rediterm/preferences.zig");
const gpa = @import("memory").gpa;

const usage =
    \\Usage: rediwm-terminal [OPTIONS] [-e COMMAND [ARGUMENT...]]
    \\
    \\Starts your shell in the current directory, or runs COMMAND in the first tab.
    \\
    \\  --hold                     Keep the first tab open after its process exits
    \\  --working-directory DIR    Start in DIR
    \\  --title TITLE              Set the window title
    \\  --app-id APP_ID            Set the Wayland application ID
    \\  --osc52-copy               Allow the focused tab to copy to the clipboard via OSC 52
    \\
    \\Ctrl+N: open a window in the current directory
    \\Ctrl+Shift+T: open a tab in the current directory    Ctrl+Shift+W: close tab
    \\Ctrl+Page Up / Page Down or Ctrl+Shift+Tab / Ctrl+Tab: previous / next tab
    \\Alt+1 through Alt+9: select tab by position
    \\Ctrl+Shift+Page Up / Page Down: move tab left / right
    \\  (with one tab, these tab keys go to the program)
    \\Ctrl+Shift+C / Ctrl+Shift+V: copy / paste    Shift+Insert: paste
    \\The titlebar menu sets the color scheme and lets you enable Ctrl+V for paste.
    \\Its Options also turn on the lantern cursor, which lights the text around it as you type.
    \\Drag a titlebar tab out to open it in a window, or onto another strip to move it there.
    \\Shift+Page Up / Page Down: scroll history    Shift: select over mouse-aware programs
    \\Ctrl+Shift+Up / Down: previous / next shell prompt in the history
    \\Ctrl+= / Ctrl+- / Ctrl+0: larger / smaller / UI text size (keypad + - 0 too)
    \\Ctrl+Shift+F: search the scrollback (Enter next, Shift+Enter previous)
    \\Ctrl+Shift+O: label the links on screen; type a label to open it, with Shift to copy it
    \\Ctrl+click: open a web link
    \\Shell integration (fish built in; Bash and zsh loaded unless REDITERM_SHELL_INTEGRATION=0):
    \\  prompt jumps, new tabs in the shell's directory, and a notice when a command
    \\  of 10 s or longer finishes out of view
    \\
;

const Options = struct {
    directory: ?[:0]const u8 = null,
    title: ?[:0]const u8 = null,
    app_id: [:0]const u8 = "rediwm-terminal",
    hold: bool = false,
    osc52_copy: bool = false,
    command: []const [*:0]const u8 = &.{},

    const Value = enum { @"working-directory", title, @"app-id" };

    fn parse(args: []const [*:0]const u8) !?Options {
        var options: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = std.mem.span(args[i]);
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return null;
            if (std.mem.eql(u8, arg, "-e")) {
                if (i + 1 == args.len) return error.MissingCommand;
                options.command = args[i + 1 ..];
                break;
            }
            if (std.mem.eql(u8, arg, "--hold")) {
                options.hold = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--osc52-copy")) {
                options.osc52_copy = true;
                continue;
            }
            if (!std.mem.startsWith(u8, arg, "--")) return error.UnexpectedArgument;
            const end = std.mem.indexOfScalar(u8, arg, '=') orelse arg.len;
            const option = std.meta.stringToEnum(Value, arg[2..end]) orelse return error.UnexpectedArgument;
            const value = if (end < arg.len) arg[end + 1 ..] else blk: {
                i += 1;
                if (i == args.len) return error.MissingOptionValue;
                break :blk std.mem.span(args[i]);
            };
            if (value.len == 0 and option != .title) return error.EmptyOptionValue;
            switch (option) {
                .@"working-directory" => options.directory = value,
                .title => options.title = value,
                .@"app-id" => options.app_id = value,
            }
        }
        return options;
    }
};

pub fn main(init: std.process.Init) !void {
    defer {
        if (@import("memory").deinit()) std.log.err("RediTerm memory leaks reported above", .{});
    }
    defer @import("ui").text.deinit();
    defer @import("ui").shell_icons.deinit();
    defer @import("icon_cache.zig").deinit();
    @import("i18n").init(init.minimal.environ, &@import("ui").text.canDraw);

    const options = (Options.parse(init.minimal.args.vector[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    }) orelse {
        std.debug.print("{s}", .{usage});
        return;
    };

    // NULL-terminated for the helper's execvp.
    const command = if (options.command.len == 0) null else try gpa.allocSentinel(?[*:0]const u8, options.command.len, null);
    defer if (command) |argv| gpa.free(argv);
    if (command) |argv| for (options.command, argv) |arg, *slot| {
        slot.* = arg;
    };

    var cwd_buf: [4096]u8 = undefined;
    const directory = options.directory orelse if (std.c.getcwd(&cwd_buf, cwd_buf.len)) |cwd|
        std.mem.span(@as([*:0]const u8, @ptrCast(cwd)))
    else
        init.minimal.environ.getPosix("HOME") orelse "/";

    const font_path = @import("app_kit").state.path(gpa, init.minimal.environ, "terminal-font") catch null;
    defer if (font_path) |file| gpa.free(file);
    const auto_copy_path = @import("app_kit").state.path(gpa, init.minimal.environ, "terminal-auto-copy-selection") catch null;
    defer if (auto_copy_path) |file| gpa.free(file);
    var auto_copy_preference = preferences.Toggle.load(init.io, auto_copy_path, true);
    const paste_path = @import("app_kit").state.path(gpa, init.minimal.environ, "terminal-ctrl-v-paste") catch null;
    defer if (paste_path) |file| gpa.free(file);
    var paste_preference = preferences.Toggle.load(init.io, paste_path, false);
    const busy_path = @import("app_kit").state.path(gpa, init.minimal.environ, "terminal-busy-caret") catch null;
    defer if (busy_path) |file| gpa.free(file);
    var busy_preference = preferences.Toggle.load(init.io, busy_path, true);
    const lantern_path = @import("app_kit").state.path(gpa, init.minimal.environ, "terminal-lantern-cursor") catch null;
    defer if (lantern_path) |file| gpa.free(file);
    var lantern_preference = preferences.Toggle.load(init.io, lantern_path, false);
    const colors_path = @import("app_kit").state.path(gpa, init.minimal.environ, "terminal-color-scheme") catch null;
    defer if (colors_path) |file| gpa.free(file);
    var colors_preference = preferences.Colors.load(init.io, colors_path);
    var app: App = .{
        .directory = directory,
        .io = init.io,
        .environ = init.minimal.environ,
        .command = if (command) |argv| argv.ptr else null,
        .title = options.title,
        .hold = options.hold,
        .osc52_copy = options.osc52_copy,
        .font_path = font_path,
        .auto_copy_preference = &auto_copy_preference,
        .paste_preference = &paste_preference,
        .busy_preference = &busy_preference,
        .lantern_preference = &lantern_preference,
        .colors_preference = &colors_preference,
        .font_delta = if (font_path) |file| preferences.loadFont(init.io, file) else 0,
    };
    defer app.deinit();
    var header_icon = @import("client_header_icon.zig").Icon.init(init.io, init.minimal.environ, options.app_id);
    defer header_icon.deinit();
    try @import("app_kit").window.run(App, &app, init, .{
        .app_id = options.app_id,
        .header_icon_context = &header_icon,
        .header_icon = @import("client_header_icon.zig").Icon.provide,
        .default_width = 760,
        .default_height = 460,
        .min_width = 240,
        .min_height = 120,
    });
}

// The actual app-kit titlebar, Terminal tab model/actions and Cairo painter,
// without a Wayland connection or a spawned shell.
test "RediTerm CSD titlebar owns checked tabs and the terminal viewport" {
    const t = std.testing;
    const c = @import("c_gfx");
    const ui = @import("ui");
    const Host = @import("app_kit").window.Host(App);
    var toggle: preferences.Toggle = .{ .file = null, .on = false };
    var colors: preferences.Colors = .{ .file = null };
    var tabs = [_]@import("rediterm/sessions.zig").Tab{
        .{ .id = 21, .fixed_title = "first" },
        .{ .id = 42, .fixed_title = "second" },
    };
    var app: App = .{
        .directory = "/",
        .io = t.io,
        .environ = .empty,
        .auto_copy_preference = &toggle,
        .paste_preference = &toggle,
        .busy_preference = &toggle,
        .lantern_preference = &toggle,
        .colors_preference = &colors,
        .started = true,
        .w = 800,
        .h = 400,
        .tabs = .{ .items = &tabs, .capacity = tabs.len },
        .selected = 1,
    };
    var host: Host = .{ .app = &app, .options = .{ .app_id = "rediwm-terminal" }, .selections = undefined };
    const initial = app.gridTop();
    const saved_height = ui.theme.global.chrome_height;
    defer ui.theme.global.chrome_height = saved_height;
    ui.theme.global.chrome_height = 46;
    const header = host.titlebarHeight();
    try t.expectEqual(@as(i32, 46), header);
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 1000, 600) orelse return error.CairoFailed;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return error.CairoFailed;
    defer c.cairo_destroy(cr);
    c.cairo_scale(cr, 1.25, 1.25);
    // A fully clipped header cannot earn a receipt and lose content tabs.
    c.cairo_save(cr);
    c.cairo_rectangle(cr, 0, @floatFromInt(header), 800, 400);
    c.cairo_clip(cr);
    try t.expect(host.renderTitlebar(cr, app.w, header) == null);
    try t.expect(!Host.header_tabs.install(&host, null));
    try t.expectEqual(initial, app.gridTop());
    c.cairo_restore(cr);

    // Record the exact pixels without local header tabs, then require the
    // real painter to change the header while leaving the body exposed.
    host.fullscreen = true;
    try t.expect(host.renderTitlebar(cr, app.w, header) == null);
    c.cairo_surface_flush(surface);
    const stride: usize = @intCast(c.cairo_image_surface_get_stride(surface));
    const pixels = c.cairo_image_surface_get_data(surface)[0 .. stride * 40];
    const fallback = try t.allocator.dupe(u8, pixels);
    defer t.allocator.free(fallback);
    host.fullscreen = false;
    const receipt = host.renderTitlebar(cr, app.w, header) orelse return error.HeaderNotPainted;
    c.cairo_surface_flush(surface);
    try t.expect(!std.mem.eql(u8, fallback, pixels));
    try t.expectEqual(initial, app.gridTop()); // no suppression until install
    try t.expect(Host.header_tabs.install(&host, receipt));
    try t.expectEqual(@as(f64, @import("rediterm/app.zig").pad), app.gridTop());
    try t.expect(ui.decoration_policy.header_tabs_left + receipt.width + 48 <= @as(f64, @floatFromInt(app.w - header)));

    // The translated actual terminal painter cannot erase header pixels.
    const drawn = try t.allocator.dupe(u8, pixels);
    defer t.allocator.free(drawn);
    c.cairo_save(cr);
    c.cairo_translate(cr, 0, @floatFromInt(header));
    c.cairo_rectangle(cr, 0, 0, 800, 400);
    c.cairo_clip(cr);
    app.render(cr);
    c.cairo_restore(cr);
    c.cairo_surface_flush(surface);
    try t.expectEqualSlices(u8, drawn, pixels);

    const left = ui.decoration_policy.header_tabs_left;
    const first = receipt.geometry.tab(0);
    try t.expect(Host.header_tabs.press(&host, left + first.x + 4, first.y + first.h / 2));
    try t.expectEqual(@as(usize, 0), app.selected);
    const old_close = receipt.geometry.close(1);
    try t.expect(Host.header_tabs.press(&host, left + old_close.x + old_close.w / 2, old_close.y + old_close.h / 2));
    try t.expect(tabs[1].hangup_at == null); // stale receipt consumed, not acted on
    const fresh = host.renderTitlebar(cr, app.w, header) orelse return error.HeaderNotPainted;
    try t.expect(!Host.header_tabs.install(&host, fresh));
    const close = fresh.geometry.close(1);
    try t.expect(Host.header_tabs.press(&host, left + close.x + close.w / 2, close.y + close.h / 2));
    try t.expect(tabs[1].hangup_at != null); // same actual close lifecycle
    try t.expect(!Host.header_tabs.press(&host, receipt.width + left + 10, 16)); // free drag gap

    app.w = 80;
    try t.expect(host.renderTitlebar(cr, app.w, header) == null);
    try t.expect(Host.header_tabs.install(&host, null));
    try t.expectEqual(initial, app.gridTop());
}
