//! Drive all windows of an app on one Wayland connection. A tab can be
//! transferred only between iterations, after all PTY readiness was drained.
const std = @import("std");
const ui = @import("ui");
const wl = @import("wayland").client.wl;
const c = @import("c_gfx");
const Options = @import("window.zig").Options;
const clipboard_slots = @import("window_clipboard.zig").clipboard_slots;
const a = std.heap.c_allocator;

pub fn run(comptime App: type, comptime Client: type, app: *App, init: std.process.Init, options: Options) !void {
    @import("platform").process.ignoreBrokenPipes();
    defer @import("settings.zig").deinitTheme();
    var watch = try @import("settings_watch.zig").Watch.init(init.io, init.minimal.environ);
    defer watch.deinit();
    defer ui.compose.flushTable();
    const display = try wl.Display.connect(null);
    defer display.disconnect();
    const locale = ui.compose.localeFromEnviron(init.minimal.environ);
    var windows: std.ArrayList(*Client) = .empty;
    var selections: Client.Selections = .{ .windows = &windows };
    defer selections.deinit();
    defer {
        for (windows.items) |window| window.destroy();
        windows.deinit(a);
    }
    try windows.ensureUnusedCapacity(a, 1);
    const first = try Client.create(display, app, options, locale, &selections, false);
    windows.appendAssumeCapacity(first);
    if (first.activation) |activation| {
        if (init.minimal.environ.getPosix("XDG_ACTIVATION_TOKEN")) |token| activation.activate(token, first.surface);
    }

    var on_ready = options.on_ready;
    var fds: std.ArrayList(c.struct_pollfd) = .empty;
    defer fds.deinit(a);
    dispatch: while (true) {
        if (display.dispatchPending() != .SUCCESS) return error.DisplayFailed;
        if (@hasDecl(App, "initDetached") or @hasDecl(App, "takeNewWindow")) processWindowRequests(App, Client, display, &windows);
        if (@hasDecl(App, "onLoop")) {
            const now = ui.key_repeat.nowMs();
            for (windows.items) |window| window.app.onLoop(now);
        }
        removeClosed(Client, &windows);
        if (windows.items.len == 0) break;

        const theme_changed = watch.poll();
        for (windows.items) |window| {
            if (theme_changed) {
                window.invalidate();
                if (@hasDecl(App, "themeChanged")) window.app.themeChanged();
            }
            window.syncTitle();
            if (Client.has_tabs) window.app.publishTitlebarTabs(&window.tabs);
            window.syncClipboard();
            if (Client.has_text_input) window.text_input.sync(window.titlebarHeight());
            try window.render();
            if (on_ready) |notify| {
                if (window == first and window.configured and !app.dirty and !app.suspended and
                    (!@hasDecl(App, "contentReady") or app.contentReady()))
                {
                    on_ready = null;
                    if (display.roundtrip() != .SUCCESS) return error.DisplayFailed;
                    if (!app.closed) notify();
                    if (app.closed or app.dirty) continue :dispatch;
                }
            }
        }

        fds.clearRetainingCapacity();
        const connection_slots = 2 + clipboard_slots + Client.primary_slots;
        try fds.resize(a, connection_slots);
        fds.items[0] = .{ .fd = display.getFd(), .events = c.POLLIN, .revents = 0 };
        fds.items[1] = .{ .fd = watch.fd(), .events = c.POLLIN, .revents = 0 };
        const now = ui.key_repeat.nowMs();
        selections.clipboard.pollFds(fds.items[2..][0..clipboard_slots]);
        if (Client.has_primary) selections.primary.pollFds(fds.items[2 + clipboard_slots ..][0..Client.primary_slots]);
        var wait = selections.clipboard.timeoutMs(now);
        if (Client.has_primary) shorten(&wait, selections.primary.timeoutMs(now));
        for (windows.items) |window| try pollFill(App, Client, window, &fds, now, &wait);

        if (!display.prepareRead()) continue;
        switch (display.flush()) {
            .SUCCESS => {},
            .AGAIN => fds.items[0].events |= c.POLLOUT,
            else => {
                display.cancelRead();
                return error.DisplayFailed;
            },
        }
        const timeout: c_int = if (wait) |ms| @intCast(std.math.clamp(ms, 0, 60_000)) else -1;
        const result = c.poll(fds.items.ptr, @intCast(fds.items.len), timeout);
        const events = fds.items[0].revents;
        if (result > 0 and events & c.POLLIN != 0) {
            if (display.readEvents() != .SUCCESS) return error.DisplayFailed;
        } else display.cancelRead();
        if (events & (c.POLLERR | c.POLLHUP) != 0) return error.DisplayFailed;

        // A finished paste lands before input that arrived with it.
        if (selections.clipboard.dispatch()) |value| {
            var received = value;
            defer received.deinit();
            if (Client.has_clipboard) if (selections.paste_target) |target| {
                if (!target.app.paste_requested) target.app.pasteText(received.bytes.items);
            };
            selections.paste_target = null;
        }
        if (display.dispatchPending() != .SUCCESS) return error.DisplayFailed;
        if (Client.has_primary) if (selections.primary.dispatch()) |value| {
            var received = value;
            defer received.deinit();
            if (selections.primary_target) |target| target.app.pastePrimary(received.bytes.items);
            selections.primary_target = null;
        };

        var offset: usize = connection_slots;
        for (windows.items) |window| {
            const app_fds = fds.items[offset..][0..window.poll_count];
            offset += window.poll_count;
            if (@hasDecl(App, "pollReady")) window.app.pollReady(app_fds);
            if (Client.has_bell and window.app.takeBell()) if (window.system_bell) |bell| bell.ring(window.surface);
        }
        if (Client.has_file_drop) selections.clipboard.dispatchDrop();
        for (windows.items) |window| window.repeatDue();
    }
    _ = display.flush();
}

fn shorten(wait: *?i64, next: ?i64) void {
    if (next) |ms| wait.* = @min(wait.* orelse ms, ms);
}

fn pollFill(comptime App: type, comptime Client: type, window: *Client, fds: *std.ArrayList(c.struct_pollfd), now: i64, wait: *?i64) !void {
    const start = fds.items.len;
    const app_fds = try fds.addManyAsSlice(a, Client.poll_slots);
    window.poll_count = if (@hasDecl(App, "pollFds")) @min(window.app.pollFds(app_fds), app_fds.len) else 0;
    for (app_fds[0..window.poll_count]) |*fd| fd.revents = 0;
    fds.shrinkRetainingCapacity(start + window.poll_count);

    if (window.app.suspended) window.key_repeat.stop();
    shorten(wait, window.key_repeat.timeoutMs(now));
    shorten(wait, window.cursor.step(now));
    if (@hasDecl(App, "timeoutMs")) shorten(wait, window.app.timeoutMs(now));
}

fn removeClosed(comptime Client: type, windows: *std.ArrayList(*Client)) void {
    var i = windows.items.len;
    while (i > 0) {
        i -= 1;
        if (windows.items[i].app.closed and windows.items[i].readyToClose()) windows.orderedRemove(i).destroy();
    }
}

fn processWindowRequests(comptime App: type, comptime Client: type, display: *wl.Display, windows: *std.ArrayList(*Client)) void {
    // Creating a window may dispatch Wayland events. Drain any requests it
    // queued before destroying a closed window and its tab strip.
    var pending = true;
    while (pending) {
        pending = false;
        const count = windows.items.len;
        for (0..count) |i| {
            const source = windows.items[i];
            if (@hasDecl(App, "takeNewWindow")) {
                const state = source.app.takeNewWindow() catch |err| blk: {
                    std.log.warn("could not prepare new window: {s}", .{@errorName(err)});
                    break :blk null;
                };
                if (state) |app| {
                    if (createOwned(App, Client, display, windows, source, app)) |window| {
                        windows.appendAssumeCapacity(window);
                    } else |err| {
                        std.log.warn("could not open new window: {s}", .{@errorName(err)});
                    }
                    pending = true;
                }
            }
            if (!@hasDecl(App, "initDetached")) continue;
            const transfer = source.app.tab_transfer orelse continue;
            source.app.tab_transfer = null;
            switch (transfer) {
                .tear_off => |id| {
                    if (!source.app.canTransferTab(id)) continue;
                    openDetached(App, Client, display, windows, source, id) catch |err| {
                        std.log.warn("could not open detached tab: {s}", .{@errorName(err)});
                    };
                    pending = true;
                },
                .drop => |drop| {
                    const target = ui.client_tabs.windowFor(windows.items, drop.target) orelse continue;
                    if (source == target) continue;
                    _ = source.app.transferTab(target.app, drop.id, drop.index) catch |err| {
                        std.log.warn("could not move tab between windows: {s}", .{@errorName(err)});
                    };
                },
            }
        }
    }
}

fn openDetached(comptime App: type, comptime Client: type, display: *wl.Display, windows: *std.ArrayList(*Client), source: *Client, id: u32) !void {
    const window = try createOwned(App, Client, display, windows, source, source.app.initDetached());
    var adopted = false;
    defer if (!adopted) window.destroy();
    if (!source.app.canTransferTab(id) or !try source.app.transferTab(window.app, id, 0)) return;
    windows.appendAssumeCapacity(window);
    adopted = true;
}

fn createOwned(comptime App: type, comptime Client: type, display: *wl.Display, windows: *std.ArrayList(*Client), source: *Client, state: App) !*Client {
    const app = a.create(App) catch |err| {
        var abandoned = state;
        abandoned.deinit();
        return err;
    };
    app.* = state;
    errdefer {
        app.deinit();
        a.destroy(app);
    }
    try windows.ensureUnusedCapacity(a, 1);
    var options = source.options;
    options.default_width = source.app.w;
    options.default_height = source.app.h;
    return Client.create(display, app, options, source.locale, source.selections, true);
}
