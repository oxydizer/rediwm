//! Properties window of the Trash itself, shown by Files (sidebar Trash) and
//! by the desktop's Trash icon. It is the file Properties window
//! (`properties.zig`) with the Trash's own facts in place of an inode's: its
//! icon, how many items it holds and how much they weigh, and no permissions.
//! The items and size come from `trash_totals.zig` on a thread that lives as
//! long as the window; until it answers the rows read "Calculating…".
const std = @import("std");
const i18n = @import("i18n");
const tr = i18n.tr;
const c = @import("c_gfx");
const icons = @import("../icon_cache.zig");
const icon_theme = @import("../icon_theme.zig");
const ui = @import("ui");
const shell_ui = ui.cairo;
const theme = ui.theme;
const chrome = ui.window_chrome;
const dialog = ui.widgets.dialog;
const button = ui.widgets.button;
const card = @import("properties_card.zig");
const capacity = @import("volume_capacity.zig");

const formatSize = @import("app_draw.zig").formatSize;
const Rect = shell_ui.Rect;
const a = std.heap.c_allocator;

pub const Action = enum { none, close, open };
pub const Target = enum { none, close, open };

const field_count = 5;

fn contentShift() f32 {
    return @max(0, @as(f32, @floatFromInt((chrome.Metrics{}).titlebarHeight())) - 49);
}

fn cardHeight() f32 {
    return card.fieldsBottom(field_count) + 22 + contentShift();
}

pub const Geometry = struct {
    box: Rect,
    close: Rect,
    open: Rect,

    pub fn init(w: i32, h: i32) Geometry {
        const width: f32 = @min(440, @as(f32, @floatFromInt(w)) - 24);
        const height: f32 = @min(cardHeight(), @as(f32, @floatFromInt(h)) - 16);
        return .{
            .box = .{ .x = (@as(f32, @floatFromInt(w)) - width) / 2, .y = (@as(f32, @floatFromInt(h)) - height) / 2, .w = width, .h = height },
            .close = dialog.closeBox(width),
            .open = card.openBox(width, -contentShift()),
        };
    }
};

fn contains(rect: Rect, x: f32, y: f32) bool {
    return x >= rect.x and y >= rect.y and x < rect.x + rect.w and y < rect.y + rect.h;
}

pub const State = struct {
    buttons: card.Buttons = .{},
    placement: dialog.Placement = .{},
    /// The Trash's `files` directory, shown as its location.
    path: []const u8 = "",
    name: []const u8 = "",
    filesystem: []const u8 = "",
    capacity: ?capacity.Capacity = null,
    error: ?capacity.Error = null,
    focus: Target = .close,
    keyboard_focus: bool = false,

    pub fn init(path: []const u8, name: []const u8) !State {
        const owned_path = try a.dupe(u8, path);
        errdefer a.free(owned_path);
        const owned_name = try a.dupe(u8, name);
        return .{ .path = owned_path, .name = owned_name };
    }

    pub fn deinit(self: *State) void {
        a.free(self.path);
        a.free(self.name);
        if (self.filesystem.len != 0) a.free(self.filesystem);
        self.* = .{};
    }

    pub fn accept(self: *State, filesystem: []const u8, value: ?capacity.Capacity, failure: ?capacity.Error) void {
        if (self.filesystem.len != 0) a.free(self.filesystem);
        self.filesystem = if (filesystem.len != 0) a.dupe(u8, filesystem) catch "" else "";
        self.capacity = value;
        self.error = failure;
    }

    pub fn geometry(self: *const State, w: i32, h: i32) Geometry {
        var geo = Geometry.init(w, h);
        geo.box = self.placement.box(geo.box, w, h);
        return geo;
    }

    pub fn pointerButton(self: *State, w: i32, h: i32, x: f64, y: f64, pressed: bool) bool {
        return self.placement.button(Geometry.init(w, h).box, w, h, x, y, pressed);
    }

    pub fn motion(self: *State, w: i32, h: i32, x: f64, y: f64) bool {
        return self.placement.motion(Geometry.init(w, h).box, w, h, x, y);
    }

    pub fn stepButtons(self: *State, now: i64, w: i32, h: i32, x: f64, y: f64) @import("ui").button_interaction.Frame {
        return self.buttons.step(now, self.geometry(w, h), x, y, contentShift(), true, self.keyboard_focus and self.focus == .close, self.keyboard_focus and self.focus == .open);
    }

    pub fn hit(self: *const State, w: i32, h: i32, x: f64, y: f64) Target {
        const geo = self.geometry(w, h);
        const px: f32 = @floatCast(x - geo.box.x);
        const py: f32 = @floatCast(y - geo.box.y);
        if (contains(geo.close, px, py)) return .close;
        if (py < 49 + contentShift() or py >= geo.box.h - 8) return .none;
        if (contains(geo.open, px, py)) return .open;
        return .none;
    }

    pub fn click(self: *State, w: i32, h: i32, x: f64, y: f64) Action {
        const target = self.hit(w, h, x, y);
        if (target == .none) return .none;
        self.keyboard_focus = false;
        self.focus = target;
        return self.activate();
    }

    fn activate(self: *const State) Action {
        return if (self.focus == .open) .open else .close;
    }

    pub fn key(self: *State, sym: u32) Action {
        if (sym == c.XKB_KEY_Escape) return .close;
        if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
            self.keyboard_focus = true;
            self.focus = if (self.focus == .close) .open else .close;
        } else if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter or sym == c.XKB_KEY_space) return self.activate();
        return .none;
    }

    /// Dims the host window behind the card, then draws it.
    pub fn draw(self: *const State, ctx: anytype, w: i32, h: i32, background: ?[4]f32, cfg: icon_theme.Config, io: std.Io) void {
        const cr: *c.cairo_t = @ptrCast(ctx);
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        shell_ui.setSource(cr, dialog.backdropColor());
        c.cairo_paint(cr);
        self.drawWindow(ctx, w, h, background, cfg, io);
    }

    /// Floating compositor prompts have no app-sized backdrop to dim.
    pub fn drawWindow(self: *const State, ctx: anytype, w: i32, h: i32, background: ?[4]f32, cfg: icon_theme.Config, io: std.Io) void {
        const cr: *c.cairo_t = @ptrCast(ctx);
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        const geo = self.geometry(w, h);
        var layer = shell_ui.Layer.begin(cr, geo.box) orelse return;
        defer layer.finish();
        const renderer = &layer.renderer;
        var palette = theme.shellPalette();
        palette.font_size = shell_ui.textSize();
        palette.button_font_size = shell_ui.textSize();
        renderer.palette = palette;
        dialog.paintWindowFrame(renderer, layer.local(), background);
        dialog.paintWindowTitle(renderer, layer.local(), tr("Properties"), .drive, null);
        button.paint(renderer, geo.close, .{ .icon = .close, .variant = .chrome, .label = tr("Close") }, self.buttons.close.state);
        // The body is the app surface: it takes the app's foreground, not the dark chrome's.
        palette.fg = theme.global.forApp().window_fg;
        renderer.palette = palette;
        renderer.clip = card.bodyClip(geo.box, contentShift());
        const shift = -contentShift();
        const art = icons.get(cfg, io, "drive-removable-media", @intFromFloat(44 * shell_ui.scaleOf(cr)));
        card.paintIdentity(renderer, geo.box.w, shift, .{
            .image = if (art) |image| .{ .pixels = image.pixels, .width = @intCast(image.size), .height = @intCast(image.size) } else null,
            .glyph = .drive,
            .name = self.name,
            .kind = tr("Mounted volume"),
        });
        card.paintOpen(renderer, geo.open, tr("Open"), self.buttons.open.state);
        var total_buf: [32]u8 = undefined;
        var used_buf: [32]u8 = undefined;
        var free_buf: [32]u8 = undefined;
        const pending = tr("Calculating…");
        const unavailable = tr("Unavailable");
        var total: []const u8 = pending;
        var used: []const u8 = pending;
        var available: []const u8 = pending;
        if (self.capacity) |info| {
            total = formatSize(@intCast(@min(info.total, std.math.maxInt(i64))), &total_buf);
            used = formatSize(@intCast(@min(info.used(), std.math.maxInt(i64))), &used_buf);
            available = formatSize(@intCast(@min(info.available, std.math.maxInt(i64))), &free_buf);
        } else if (self.error != null) {
            total = unavailable;
            used = unavailable;
            available = unavailable;
        }
        const labels = [field_count][]const u8{ tr("Location"), tr("Filesystem"), tr("Capacity"), tr("Used"), tr("Available") };
        const values = [field_count][]const u8{
            self.path,
            if (self.filesystem.len == 0) unavailable else self.filesystem,
            total,
            used,
            available,
        };
        card.paintFields(renderer, geo.box.w, shift, &labels, &values);
    }
};

test "volume properties accept capacity and support unknown values" {
    var state = try State.init("/mnt/disk", "Disk");
    defer state.deinit();
    try std.testing.expect(state.capacity == null and state.error == null);
    state.accept("ext4", .{ .total = 1024, .free = 128, .available = 100 }, null);
    try std.testing.expectEqualStrings("ext4", state.filesystem);
    try std.testing.expectEqual(@as(u64, 896), state.capacity.?.used());
    state.accept("", null, error.MountChanged);
    try std.testing.expect(state.capacity == null and state.error == error.MountChanged);
}
