//! Embedded monochrome SVG glyphs. Cache alpha at the device-pixel size;
//! tinting happens at paint time, so hover/selection never rerasterizes SVGs.
const std = @import("std");
// Shell glyph identities. Supplied SVGs are embedded and cached as alpha
// masks by shell_icons.zig; remaining glyphs use paint.zig's SDF primitives.
// App icons still use the separate XDG-theme lookup keyed by app_id.
pub const IconId = enum {
    git_branch,
    generic,
    folder,
    document,
    terminal,
    settings,
    keyboard,
    edit,
    browser,
    search,
    chevron_up,
    chevron_down,
    /// A filled triangle pointing up, distinct from the `chevron_up` stroke:
    /// the circular switcher's hub points toward the selected sector with it.
    caret_up,
    close,
    minimize,
    maximize,
    checkmark,
    /// Speaker + three waves — also used as "high" for the mic level, since
    /// there is no separate low/high distinction for input devices.
    volume,
    volume_low,
    volume_zero,
    volume_medium,
    volume_muted,
    mic,
    mic_outline,
    mic_muted,
    brightness,
    caps_lock,
    wifi,
    ethernet,
    globe,
    mouse,
    display,
    music,
    headphones,
    bluetooth,
    battery,
    notification,
    plus,
    grid,
    drag_handle,
    power,
    reboot,
    restart_shell,
    clock,
    logout,
    lock,
    @"suspend",
    /// Gauge whose needle points low, center and high for the three power
    /// profiles.
    power_saver,
    power_balanced,
    power_performance,
    /// Password reveal toggle: `eye` while the secret is shown, `eye_off`
    /// while it is hidden.
    eye,
    eye_off,
    chevron_left,
    chevron_right,
    /// A capture region: four corner brackets.
    region,
    // Files' toolbar.
    refresh,
    cut,
    copy,
    paste,
    trash,
    /// Filled bin used by the desktop's built-in Trash icon.
    trash_can,
    trash_can_full,
    play,
    pause,
    /// Media transport: a bar before a leftward triangle, its mirror, and a square.
    skip_previous,
    skip_next,
    stop,
    /// Repeat (MPRIS LoopStatus): a loop of two arrows, and with a 1 inside.
    repeat,
    repeat_one,
    captions,
    view_grid,
    view_list,
    sort,
    filter,
    file_modified,
    file_size,
    // Images' toolbar.
    zoom_in,
    zoom_out,
    rotate,
    crop,
    undo,
    save,
    fit,
    print,
    home,
    open,
    // Files' devices.
    usb_stick,
    drive,
    eject,
    more,
    users,
    squares,
    divide,
    touchpad,
    trackball,
    cpu,
    ram,
    /// Firewall: a shield with a check mark.
    shield,
    /// The taskbar's desktop mode item: overlapping windows (Canvas), a
    /// master-and-stack split (Tiling) and columns running on (Scrolling).
    desktop_canvas,
    desktop_tiles,
    desktop_scroll,
    /// Start menu: pin an application, unpin it, and its open windows.
    pin,
    pin_off,
    layers,
    hourglass,
    stopwatch,
    sticky_note,
    camera,
    video_camera,
    /// A bell with a slash: notifications are quiet.
    notification_muted,
    send,
    link,
    qr_code,
    archive,
    picture,
};

const renderer = @import("svg.zig");
/// The start-button logo; not an `IconId` glyph because it keeps its own colors.
pub const redi_logo = @embedFile("redi-logo");
/// The Settings app's color icon (`settings_icon_name`), for when neither the
/// active pack nor an installed icon theme has one.
pub const settings_icon_png = @embedFile("rediwm-settings-icon");
pub const settings_icon_name = "rediwm-settings";
pub const paint_icon_svg = @embedFile("rediwm-paint-icon");
pub const paint_icon_name = "rediwm-paint";

pub const Mask = struct {
    alpha: []u8,
    size: i32,

    pub fn sample(mask: Mask, x: f32, y: f32) f32 {
        const ix: i32 = @intFromFloat(@floor(x));
        const iy: i32 = @intFromFloat(@floor(y));
        const fx = x - @floor(x);
        const fy = y - @floor(y);
        return (mask.at(ix, iy) * (1 - fx) + mask.at(ix + 1, iy) * fx) * (1 - fy) +
            (mask.at(ix, iy + 1) * (1 - fx) + mask.at(ix + 1, iy + 1) * fx) * fy;
    }

    fn at(mask: Mask, x: i32, y: i32) f32 {
        if (x < 0 or y < 0 or x >= mask.size or y >= mask.size) return 0;
        return @as(f32, @floatFromInt(mask.alpha[@intCast(y * mask.size + x)])) / 255;
    }
};

const Entry = struct { id: IconId, mask: Mask };
var cache: [64]?Entry = @splat(null);
var next: usize = 0;

var overrides: [@typeInfo(IconId).@"enum".field_names.len]?[]u8 = @splat(null);
var pack_root: []const u8 = "";
var source_mutex: std.posix.system.pthread_mutex_t = .{};

pub fn configure(io: std.Io, root: []const u8) void {
    _ = std.posix.system.pthread_mutex_lock(&source_mutex);
    defer _ = std.posix.system.pthread_mutex_unlock(&source_mutex);
    clearPack();
    pack_root = if (root.len > 0) std.heap.c_allocator.dupe(u8, root) catch "" else "";
    if (root.len == 0) return;
    inline for (.{
        .{ IconId.git_branch, "git-branch" },
        .{ IconId.home, "home" },
        .{ IconId.folder, "folder" },
        .{ IconId.terminal, "terminal" },
        .{ IconId.edit, "edit" },
        .{ IconId.keyboard, "keyboard" },
        .{ IconId.settings, "settings" },
        .{ IconId.mouse, "mouse" },
        .{ IconId.touchpad, "touchpad" },
        .{ IconId.trackball, "trackball" },
        .{ IconId.display, "display" },
        .{ IconId.headphones, "headphones" },
        .{ IconId.music, "music" },
        .{ IconId.wifi, "wifi" },
        .{ IconId.ethernet, "ethernet" },
        .{ IconId.globe, "globe" },
        .{ IconId.bluetooth, "bluetooth" },
        .{ IconId.battery, "battery" },
        .{ IconId.notification, "notification-bell" },
        .{ IconId.notification_muted, "notification-bell-muted" },
        .{ IconId.volume_low, "speaker" },
        .{ IconId.volume_zero, "speaker-zero" },
        .{ IconId.volume_low, "speaker-low" },
        .{ IconId.volume_medium, "speaker-medium" },
        .{ IconId.volume, "speaker-high" },
        .{ IconId.volume_muted, "speaker-xmark" },
        .{ IconId.clock, "clock" },
        .{ IconId.hourglass, "hourglass" },
        .{ IconId.stopwatch, "stopwatch" },
        .{ IconId.cpu, "cpu" },
        .{ IconId.ram, "ram" },
        .{ IconId.lock, "lock" },
        .{ IconId.logout, "logout" },
        .{ IconId.reboot, "restart" },
        .{ IconId.power, "power-button" },
        .{ IconId.eye, "eye" },
        .{ IconId.eye_off, "eye-off" },
        .{ IconId.refresh, "refresh" },
        .{ IconId.cut, "cut" },
        .{ IconId.copy, "copy" },
        .{ IconId.paste, "paste" },
        .{ IconId.trash, "trash-outline" },
        .{ IconId.trash_can, "trash" },
        .{ IconId.view_grid, "view-grid" },
        .{ IconId.view_list, "view-list" },
        .{ IconId.sort, "sort" },
        .{ IconId.filter, "filter" },
        .{ IconId.zoom_in, "zoom-in" },
        .{ IconId.zoom_out, "zoom-out" },
        .{ IconId.rotate, "rotate" },
        .{ IconId.crop, "crop" },
        .{ IconId.undo, "undo" },
        .{ IconId.save, "save" },
        .{ IconId.fit, "fit" },
        .{ IconId.print, "print" },
        .{ IconId.open, "open" },
        .{ IconId.usb_stick, "usb-stick" },
        .{ IconId.drive, "drive" },
        .{ IconId.eject, "eject" },
        .{ IconId.users, "users" },
        .{ IconId.squares, "squares" },
        .{ IconId.divide, "divide" },
        .{ IconId.shield, "shield" },
        .{ IconId.desktop_canvas, "desktop-canvas" },
        .{ IconId.desktop_tiles, "desktop-tiles" },
        .{ IconId.desktop_scroll, "desktop-scroll" },
        .{ IconId.pin, "pin" },
        .{ IconId.sticky_note, "sticky-note" },
        .{ IconId.pin_off, "pin-off" },
        .{ IconId.layers, "layers" },
        .{ IconId.repeat, "repeat" },
        .{ IconId.repeat_one, "repeat-one" },
        .{ IconId.send, "send" },
        .{ IconId.link, "link" },
        .{ IconId.qr_code, "qr-code" },
        .{ IconId.archive, "archive" },
        .{ IconId.picture, "picture" },
    }) |pair| {
        loadOverride(io, root, pair[0], pair[1]);
    }
}

fn loadOverride(io: std.Io, root: []const u8, id: IconId, name: []const u8) void {
    const path = std.fmt.allocPrint(std.heap.c_allocator, "{s}/glyphs/{s}.svg", .{ root, name }) catch return;
    defer std.heap.c_allocator.free(path);
    var i: usize = 1;
    while (i < path.len) : (i += 1) if (path[i] == '/') {
        const part = std.Io.Dir.cwd().statFile(io, path[0..i], .{ .follow_symlinks = false }) catch return;
        if (part.kind == .sym_link) return;
    };
    const bytes = @import("platform").fs.readRegular(std.heap.c_allocator, path, 64 * 1024, false) catch return;
    if (overrides[@backingInt(id)]) |old| std.heap.c_allocator.free(old);
    overrides[@backingInt(id)] = bytes;
}

pub fn deinitPack() void {
    _ = std.posix.system.pthread_mutex_lock(&source_mutex);
    defer _ = std.posix.system.pthread_mutex_unlock(&source_mutex);
    clearPack();
}

fn clearPack() void {
    deinit();
    for (&overrides) |*entry| {
        if (entry.*) |bytes| std.heap.c_allocator.free(bytes);
        entry.* = null;
    }
    if (pack_root.len > 0) std.heap.c_allocator.free(pack_root);
    pack_root = "";
}

fn source(id: IconId) ?[]const u8 {
    if (overrides[@backingInt(id)]) |bytes| return bytes;
    return builtinSource(id);
}

fn builtinSource(id: IconId) ?[]const u8 {
    return switch (id) {
        .git_branch => @embedFile("shell-icon-git-branch"),
        .home => @embedFile("shell-icon-home"),
        .folder => @embedFile("shell-icon-folder"),
        .terminal => @embedFile("shell-icon-terminal"),
        .edit => @embedFile("shell-icon-edit"),
        .keyboard => @embedFile("shell-icon-keyboard"),
        .settings => @embedFile("shell-icon-settings"),
        .mouse => @embedFile("shell-icon-mouse"),
        .touchpad => @embedFile("shell-icon-touchpad"),
        .trackball => @embedFile("shell-icon-trackball"),
        .display => @embedFile("shell-icon-display"),
        .headphones => @embedFile("shell-icon-headphones"),
        .music => @embedFile("shell-icon-music"),
        .wifi => @embedFile("shell-icon-wifi"),
        .ethernet => @embedFile("shell-icon-ethernet"),
        .globe => @embedFile("shell-icon-globe"),
        .bluetooth => @embedFile("shell-icon-bluetooth"),
        .battery => @embedFile("shell-icon-battery"),
        .notification => @embedFile("shell-icon-notification-bell"),
        .notification_muted => @embedFile("shell-icon-notification-bell-muted"),
        .volume => @embedFile("shell-icon-speaker-high"),
        .volume_zero => @embedFile("shell-icon-speaker-zero"),
        .volume_low => @embedFile("shell-icon-speaker-low"),
        .volume_medium => @embedFile("shell-icon-speaker-medium"),
        .volume_muted => @embedFile("shell-icon-speaker-xmark"),
        .clock => @embedFile("shell-icon-clock"),
        .hourglass => @embedFile("shell-icon-hourglass"),
        .stopwatch => @embedFile("shell-icon-stopwatch"),
        .cpu => @embedFile("shell-icon-cpu"),
        .ram => @embedFile("shell-icon-ram"),
        .lock => @embedFile("shell-icon-lock"),
        .logout => @embedFile("shell-icon-logout"),
        .reboot => @embedFile("shell-icon-restart"),
        .power => @embedFile("shell-icon-power-button"),
        .eye => @embedFile("shell-icon-eye"),
        .eye_off => @embedFile("shell-icon-eye-off"),
        .refresh => @embedFile("shell-icon-refresh"),
        .cut => @embedFile("shell-icon-cut"),
        .copy => @embedFile("shell-icon-copy"),
        .paste => @embedFile("shell-icon-paste"),
        .trash => @embedFile("shell-icon-trash-outline"),
        .trash_can => @embedFile("shell-icon-trash"),
        .trash_can_full => @embedFile("shell-icon-trash-full"),
        .view_grid => @embedFile("shell-icon-view-grid"),
        .view_list => @embedFile("shell-icon-view-list"),
        .sort => @embedFile("shell-icon-sort"),
        .filter => @embedFile("shell-icon-filter"),
        .zoom_in => @embedFile("shell-icon-zoom-in"),
        .zoom_out => @embedFile("shell-icon-zoom-out"),
        .rotate => @embedFile("shell-icon-rotate"),
        .crop => @embedFile("shell-icon-crop"),
        .undo => @embedFile("shell-icon-undo"),
        .save => @embedFile("shell-icon-save"),
        .fit => @embedFile("shell-icon-fit"),
        .print => @embedFile("shell-icon-print"),
        .open => @embedFile("shell-icon-open"),
        .usb_stick => @embedFile("shell-icon-usb-stick"),
        .drive => @embedFile("shell-icon-drive"),
        .eject => @embedFile("shell-icon-eject"),
        .users => @embedFile("shell-icon-users"),
        .squares => @embedFile("shell-icon-squares"),
        .divide => @embedFile("shell-icon-divide"),
        .shield => @embedFile("shell-icon-shield"),
        .desktop_canvas => @embedFile("shell-icon-desktop-canvas"),
        .desktop_tiles => @embedFile("shell-icon-desktop-tiles"),
        .desktop_scroll => @embedFile("shell-icon-desktop-scroll"),
        .pin => @embedFile("shell-icon-pin"),
        .sticky_note => @embedFile("shell-icon-sticky-note"),
        .pin_off => @embedFile("shell-icon-pin-off"),
        .layers => @embedFile("shell-icon-layers"),
        .repeat => @embedFile("shell-icon-repeat"),
        .repeat_one => @embedFile("shell-icon-repeat-one"),
        .send => @embedFile("shell-icon-send"),
        .link => @embedFile("shell-icon-link"),
        .qr_code => @embedFile("shell-icon-qr-code"),
        .archive => @embedFile("shell-icon-archive"),
        .picture => @embedFile("shell-icon-picture"),
        else => null,
    };
}

/// Bundled fallback mask owned by the desktop's scan worker.
pub fn getOwned(id: IconId, size: i32) ?Mask {
    return rasterize(builtinSource(id) orelse return null, size);
}

pub fn get(id: IconId, requested_size: i32) ?Mask {
    const svg = source(id) orelse return null;
    const size = std.math.clamp(requested_size, 1, 256);
    for (cache) |entry| if (entry) |entry_value| {
        if (entry_value.id == id and entry_value.mask.size == size) return entry_value.mask;
    };
    const mask = rasterize(svg, size) orelse rasterize(builtinSource(id) orelse return null, size) orelse return null;
    if (cache[next]) |old| std.heap.c_allocator.free(old.mask.alpha);
    cache[next] = .{ .id = id, .mask = mask };
    next = (next + 1) % cache.len;
    return mask;
}

pub fn deinit() void {
    for (&cache) |*entry| {
        if (entry.*) |entry_value| std.heap.c_allocator.free(entry_value.mask.alpha);
        entry.* = null;
    }
    next = 0;
}

fn rasterize(svg: []const u8, size: i32) ?Mask {
    if (size <= 0) return null;
    const a = std.heap.c_allocator;
    const pixels = renderer.rasterize(a, svg, @intCast(size)) catch return null;
    defer a.free(pixels);
    const alpha = a.alloc(u8, pixels.len) catch return null;
    for (pixels, alpha) |pixel, *coverage| coverage.* = @intCast(pixel >> 24);
    return .{ .alpha = alpha, .size = size };
}

test "bundled shell SVGs render nonempty transparent masks at fractional scales" {
    defer deinit();
    for ([_]IconId{ .print, .usb_stick, .drive, .eject, .home, .settings, .mouse, .touchpad, .trackball, .display, .music, .headphones, .wifi, .bluetooth, .battery, .notification, .notification_muted, .volume, .volume_muted, .power, .clock, .hourglass, .stopwatch, .cpu, .ram, .lock, .logout, .reboot, .divide }) |id| {
        for ([_]i32{ 24, 36, 48 }) |size| {
            const mask = get(id, size) orelse return error.InvalidShellIcon;
            var visible = false;
            var transparent = false;
            for (mask.alpha) |a| {
                visible = visible or a > 0;
                transparent = transparent or a == 0;
            }
            try std.testing.expect(visible and transparent);
            try std.testing.expectEqual(mask.alpha.ptr, get(id, size).?.alpha.ptr);
        }
    }
}


test "desktop Trash fallback masks are distinct" {
    for ([_]i32{ 24, 36, 48 }) |size| {
        const empty = getOwned(.trash_can, size) orelse return error.InvalidShellIcon;
        defer std.heap.c_allocator.free(empty.alpha);
        const full = getOwned(.trash_can_full, size) orelse return error.InvalidShellIcon;
        defer std.heap.c_allocator.free(full.alpha);
        for ([_]Mask{ empty, full }) |mask| {
            try std.testing.expect(std.mem.indexOfScalar(u8, mask.alpha, 0) != null);
            try std.testing.expect(std.mem.indexOfNone(u8, mask.alpha, &.{0}) != null);
        }
        try std.testing.expect(!std.mem.eql(u8, empty.alpha, full.alpha));
    }
}

test "speaker states have distinct raster masks at tray sizes" {
    defer deinit();
    const ids = [_]IconId{ .volume_zero, .volume_low, .volume_medium, .volume, .volume_muted };
    for ([_]i32{ 16, 20, 24, 36, 48 }) |size| {
        for (ids, 0..) |id, i| {
            const a = get(id, size) orelse return error.InvalidShellIcon;
            for (ids[0..i]) |other| {
                const b = get(other, size) orelse return error.InvalidShellIcon;
                try std.testing.expect(!std.mem.eql(u8, a.alpha, b.alpha));
            }
        }
    }
}


test "notification bell and muted bell are distinct at tray sizes" {
    defer deinit();
    for ([_]i32{ 16, 20, 24, 36, 48 }) |size| {
        const bell = get(.notification, size) orelse return error.InvalidShellIcon;
        const muted = get(.notification_muted, size) orelse return error.InvalidShellIcon;
        try std.testing.expect(!std.mem.eql(u8, bell.alpha, muted.alpha));
    }
}
