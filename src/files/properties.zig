//! A Properties snapshot owned independently of directory refreshes.
const std = @import("std");
const io_thread_guard = @import("io_thread_guard.zig");
const i18n = @import("i18n");
const tr = i18n.tr;
const c = @import("c.zig").api;
const mime_db = @import("../mime_db.zig");
const ui = @import("ui").cairo;
const theme = @import("ui").theme;
const scrollbar = @import("ui").widgets.scrollbar;
const chrome = @import("ui").window_chrome;
const frame = @import("ui").widgets.dialog;
const button = @import("ui").widgets.button;
const checkbox = @import("ui").widgets.checkbox;
const icons = @import("../icon_cache.zig");
const icon_theme = @import("../icon_theme.zig");
const card = @import("properties_card.zig");
const dirsize = @import("dirsize.zig");
const formatSize = @import("ui").value_format.formatSize;
const Rect = ui.Rect;
const centeredTextX = @import("ui").paint.centeredTextX;

pub const Action = union(enum) { none, close, open, permission: usize };
pub const PermissionState = enum { off, on, mixed };
pub const Identity = struct {
    device: @FieldType(c.struct_stat, "st_dev"),
    inode: @FieldType(c.struct_stat, "st_ino"),

    fn of(st: c.struct_stat) Identity {
        return .{ .device = st.st_dev, .inode = st.st_ino };
    }
};
pub const PermissionTarget = struct { path: [:0]const u8, identity: ?Identity };
pub const Selected = struct { target: PermissionTarget, mode: ?c.mode_t, owned: bool };
pub const PermissionResult = struct {
    mode: ?c.mode_t = null,
    failure: ?anyerror = null,
    changed: bool = false,
};

// Dialog cells are row-major, while Unix permission bits are grouped by owner.
fn permissionIndex(cell: usize) usize {
    return (cell % 3) * 3 + cell / 3;
}
fn contentShift() f32 {
    return @max(0, @as(f32, @floatFromInt((chrome.Metrics{}).titlebarHeight())) - 49);
}

fn fullHeight() f32 {
    return 520 + card.field_step + contentShift();
}

pub const Geometry = struct {
    box: Rect,
    close: Rect,
    open: Rect,
    scroll: f32,

    pub fn init(w: i32, h: i32, offset: f32) Geometry {
        const width: f32 = @min(440, @as(f32, @floatFromInt(w)) - 24);
        const height: f32 = @min(fullHeight(), @as(f32, @floatFromInt(h)) - 16);
        const scroll = std.math.clamp(offset, 0, fullHeight() - height);
        return .{
            .box = .{ .x = (@as(f32, @floatFromInt(w)) - width) / 2, .y = (@as(f32, @floatFromInt(h)) - height) / 2, .w = width, .h = height },
            .close = frame.closeBox(width),
            .open = card.openBox(width, scroll - contentShift()),
            .scroll = scroll,
        };
    }

    pub fn permission(self: Geometry, index: usize) Rect {
        const col: f32 = @floatFromInt(index % 3);
        const row: f32 = @floatFromInt(index / 3);
        const step = (self.box.w - 126) / 3;
        return .{ .x = 114 + (col + 0.5) * step - 9, .y = 412 + contentShift() + row * 34 - self.scroll, .w = 24, .h = 28 };
    }
};

pub const State = struct {
    placement: frame.Placement = .{},
    allocator: std.mem.Allocator,
    path: [:0]const u8 = "",
    fd: c_int = -1,
    stat: c.struct_stat = std.mem.zeroes(c.struct_stat),
    created: ?i64 = null,
    description: []const u8 = "",
    owner: []const u8 = "",
    group: []const u8 = "",
    selection: []Selected = &.{},
    preview: ?icons.Entry = null,
    focus: usize = 0, // Close, Open, then the nine permission cells.
    scroll: f32 = 0,
    message: []const u8 = "",
    permission_pending: bool = false,
    permission_failures: ?usize = null,
    permissions_allowed: bool = true,
    protected_home: bool = false,
    keyboard_focus: bool = false,
    /// A folder's Size and On disk, added up while the dialog is open
    /// (`dirsize.zig`); a file's come from `stat`.
    sizes: ?*dirsize.Job = null,
    /// The finished totals have been painted.
    sizes_shown: bool = false,

    pub fn geometry(self: *const State, w: i32, h: i32) Geometry {
        var g = Geometry.init(w, h, self.scroll);
        g.box = self.placement.box(g.box, w, h);
        return g;
    }

    pub fn pointerButton(self: *State, w: i32, h: i32, x: f64, y: f64, pressed: bool) bool {
        return self.placement.button(Geometry.init(w, h, self.scroll).box, w, h, x, y, pressed);
    }

    pub fn motion(self: *State, w: i32, h: i32, x: f64, y: f64) bool {
        return self.placement.motion(Geometry.init(w, h, self.scroll).box, w, h, x, y);
    }

    pub fn init(a: std.mem.Allocator, path: []const u8, preview: ?icons.Entry) !State {
        io_thread_guard.blocking("properties.State.init");
        const owned = try a.dupeSentinel(u8, path, 0);
        errdefer a.free(owned);
        // O_PATH pins the inode without reading a file, opening a device or
        // blocking on a FIFO. A symlink describes the link itself.
        const fd = c.open(owned, c.O_PATH | c.O_NOFOLLOW | c.O_CLOEXEC);
        if (fd < 0) return error.StatFailed;
        errdefer _ = c.close(fd);
        var st: c.struct_stat = undefined;
        if (c.fstat(fd, &st) != 0) return error.StatFailed;
        const description = try describe(a, owned, st.st_mode);
        errdefer a.free(description);
        const owner = if (c.getpwuid(st.st_uid)) |pw| try a.dupe(u8, std.mem.span(pw.*.pw_name)) else try std.fmt.allocPrint(a, "{d}", .{st.st_uid});
        errdefer a.free(owner);
        const group = if (c.getgrgid(st.st_gid)) |gr| try a.dupe(u8, std.mem.span(gr.*.gr_name)) else try std.fmt.allocPrint(a, "{d}", .{st.st_gid});
        errdefer a.free(group);
        var result: State = .{ .allocator = a, .path = owned, .fd = fd, .stat = st, .description = description, .owner = owner, .group = group };
        if (comptime @hasDecl(c, "struct_statx")) {
            var sx: c.struct_statx = undefined;
            if (c.statx(fd, "", c.AT_EMPTY_PATH | c.AT_SYMLINK_NOFOLLOW, c.STATX_BTIME, &sx) == 0 and sx.stx_mask & c.STATX_BTIME != 0) result.created = sx.stx_btime.tv_sec;
        } else if (comptime @hasField(c.struct_stat, "st_birthtim")) {
            result.created = st.st_birthtim.tv_sec; // FreeBSD's stat carries the creation time
        }
        if (preview) |im| result.preview = .{ .pixels = try a.dupe(u32, im.pixels), .size = im.size };
        return result;
    }

    pub fn deinit(self: *State) void {
        if (self.sizes) |job| {
            job.cancel();
            job.unref();
            self.sizes = null;
        }
        if (self.selection.len != 0) {
            for (self.selection) |item| self.allocator.free(item.target.path);
            self.allocator.free(self.selection);
        } else {
            _ = c.close(self.fd);
            self.allocator.free(self.path);
            self.allocator.free(self.description);
            self.allocator.free(self.owner);
            self.allocator.free(self.group);
        }
        if (self.preview) |im| self.allocator.free(im.pixels);
    }

    pub fn initSelection(a: std.mem.Allocator, paths: []const []const u8) !State {
        io_thread_guard.blocking("properties.State.initSelection");
        if (paths.len == 1) return init(a, paths[0], null);
        var selected: std.ArrayList(Selected) = .empty;
        defer {
            for (selected.items) |item| a.free(item.target.path);
            selected.deinit(a);
        }
        const uid = c.geteuid();
        for (paths) |path| {
            const owned = try a.dupeSentinel(u8, path, 0);
            errdefer a.free(owned);
            var st: c.struct_stat = undefined;
            const readable = c.lstat(owned, &st) == 0;
            if (!readable and (std.c._errno().* == c.ENOENT or std.c._errno().* == c.ENOTDIR)) {
                a.free(owned);
                continue;
            }
            try selected.append(a, .{
                .target = .{ .path = owned, .identity = if (readable) Identity.of(st) else null },
                .mode = if (readable) st.st_mode else null,
                .owned = readable and (uid == 0 or uid == st.st_uid),
            });
        }
        return switch (selected.items.len) {
            0 => error.StatFailed,
            1 => init(a, selected.items[0].target.path, null),
            else => .{ .allocator = a, .selection = try selected.toOwnedSlice(a) },
        };
    }

    /// The host must deep-copy targets before releasing this request.
    pub fn preparePermission(self: *State, bit: usize) !?[]PermissionTarget {
        if (bit >= 9 or self.permission_pending or !self.editable()) return null;
        const targets = try self.allocator.alloc(PermissionTarget, @max(1, self.selection.len));
        if (self.selection.len == 0) {
            targets[0] = self.singleTarget();
        } else {
            for (targets, self.selection) |*target, item| target.* = item.target;
        }
        self.permission_pending = true;
        self.permission_failures = null;
        self.message = "";
        return targets;
    }

    pub fn permissionFailed(self: *State) void {
        self.permission_pending = false;
        self.permission_failures = null;
        self.message = tr("Could not change permissions");
    }

    pub fn applyPermissionResults(self: *State, results: []const PermissionResult) void {
        self.permission_pending = false;
        if (results.len != @max(1, self.selection.len)) return self.permissionFailed();
        if (self.selection.len == 0) {
            const item = results[0];
            if (item.mode) |mode| self.stat.st_mode = mode;
            self.message = if (item.failure) |err| permissionError(err) else tr("Permissions updated");
        } else {
            var failed: usize = 0;
            for (self.selection, results) |*selected, item| {
                selected.mode = item.mode;
                failed += @intFromBool(item.failure != null);
            }
            self.permission_failures = failed;
        }
    }

    pub fn singleTarget(self: *const State) PermissionTarget {
        return .{ .path = self.path, .identity = Identity.of(self.stat) };
    }

    /// Whether the folder's totals are still being added up.
    /// Queue roots without opening a directory on the UI thread.
    pub fn startSizes(self: *State, pool: *dirsize.Pool) void {
        if (self.sizes != null or (self.selection.len == 0 and !self.isDirectory())) return;
        if (self.selection.len == 0) {
            self.sizes = pool.startSelection(&.{self.path}) catch null;
            return;
        }
        const paths = self.allocator.alloc([]const u8, self.selection.len) catch return;
        defer self.allocator.free(paths);
        for (paths, self.selection) |*path, item| path.* = item.target.path;
        self.sizes = pool.startSelection(paths) catch null;
    }

    pub fn sizesRunning(self: *const State) bool {
        const job = self.sizes orelse return false;
        return !job.isDone();
    }

    /// True when the totals changed since the last paint: while they run,
    /// and once more when they finish.
    pub fn pollSizes(self: *State) bool {
        const job = self.sizes orelse return false;
        if (!job.isDone()) return true;
        if (self.sizes_shown) return false;
        self.sizes_shown = true;
        return true;
    }

    pub const Totals = struct {
        bytes: i64,
        allocated: i64,
        files: usize = 0,
        dirs: usize = 0,
        state: TotalsState,
    };

    /// A file's own sizes, or a folder's as far as they are added up.
    pub fn totals(self: *const State) Totals {
        if (self.selection.len == 0 and !self.isDirectory()) return .{
            .bytes = @max(0, self.stat.st_size),
            .allocated = @as(i64, @intCast(@max(0, self.stat.st_blocks))) * 512,
            .state = .exact,
        };
        const job = self.sizes orelse return .{ .bytes = 0, .allocated = 0, .state = .unknown };
        const done = job.isDone();
        return .{
            .bytes = job.bytes.load(.acquire),
            .allocated = job.allocated.load(.acquire),
            .files = job.files.load(.acquire),
            .dirs = job.dirs.load(.acquire),
            .state = if (!done) .running else if (job.partial.load(.acquire)) .partial else .exact,
        };
    }

    pub fn isDirectory(self: *const State) bool {
        return self.stat.st_mode & c.S_IFMT == c.S_IFDIR;
    }

    fn editable(self: *const State) bool {
        if (!self.permissions_allowed) return false;
        if (self.selection.len != 0) {
            for (self.selection) |item| {
                if (item.owned and item.mode != null and item.mode.? & c.S_IFMT != c.S_IFLNK) return true;
            }
            return false;
        }
        return self.stat.st_mode & c.S_IFMT != c.S_IFLNK and (c.geteuid() == 0 or c.geteuid() == self.stat.st_uid);
    }

    const ModeBits = struct { all: c.mode_t, any: c.mode_t };

    fn modeBits(self: *const State) ModeBits {
        if (self.selection.len == 0) {
            const bits = self.stat.st_mode & 0o7777;
            return .{ .all = bits, .any = bits };
        }
        var bits: ModeBits = .{ .all = 0o7777, .any = 0 };
        for (self.selection) |item| {
            const mode = item.mode orelse return .{ .all = 0, .any = 0o7777 };
            bits.all &= mode;
            bits.any |= mode & 0o7777;
        }
        return bits;
    }

    pub fn permissionState(self: *const State, index: usize) PermissionState {
        return stateOfBit(self.modeBits(), index);
    }

    fn stateOfBit(bits: ModeBits, index: usize) PermissionState {
        const bit = permissionBit(index);
        return if (bits.all & bit != 0) .on else if (bits.any & bit == 0) .off else .mixed;
    }

    pub fn modeText(self: *const State, buf: *[8]u8) []const u8 {
        const bits = self.modeBits();
        for (0..4) |i| {
            const shift: std.math.Log2Int(c.mode_t) = @intCast((3 - i) * 3);
            const all = (bits.all >> shift) & 7;
            const any = (bits.any >> shift) & 7;
            buf[i] = if (all == any) '0' + @as(u8, @intCast(all)) else '?';
        }
        return buf[if (buf[0] == '0') @as(usize, 1) else 0..4];
    }

    pub fn metadataValues(self: *const State, created_buf: []u8, modified_buf: []u8) [5][]const u8 {
        if (self.selection.len != 0) return @splat("");
        return .{ date(self.created, created_buf), date(self.stat.st_mtim.tv_sec, modified_buf), std.fs.path.dirname(self.path) orelse "/", self.owner, self.group };
    }

    pub fn hit(self: *const State, w: i32, h: i32, x: f64, y: f64) usize {
        const g = self.geometry(w, h);
        const px: f32 = @floatCast(x - g.box.x);
        const py: f32 = @floatCast(y - g.box.y);
        if (contains(g.close, px, py)) return 1;
        if (py < 49 + contentShift() or py >= g.box.h - 8) return 0;
        if (self.selection.len == 0 and contains(g.open, px, py)) return 2;
        for (0..9) |i| if (contains(g.permission(i), px, py)) return 3 + i;
        return 0;
    }

    pub fn click(self: *State, w: i32, h: i32, x: f64, y: f64) Action {
        const target = self.hit(w, h, x, y);
        if (target == 0) return .none;
        self.keyboard_focus = false;
        self.focus = target - 1;
        return self.activate();
    }

    fn activate(self: *State) Action {
        return switch (self.focus) {
            0 => .close,
            1 => if (self.selection.len == 0) .open else .none,
            else => if (self.editable() and !self.permission_pending) .{ .permission = permissionIndex(self.focus - 2) } else .none,
        };
    }

    pub fn key(self: *State, sym: u32, shift: bool, w: i32, h: i32) Action {
        if (sym == c.XKB_KEY_Escape) return .close;
        if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
            self.keyboard_focus = true;
            const grouped = self.selection.len != 0;
            const count: usize = @as(usize, if (grouped) 1 else 2) + @as(usize, if (self.editable()) 9 else 0);
            const current = self.focus - @intFromBool(grouped and self.focus >= 2);
            const next = (current + @as(usize, if (shift or sym == c.XKB_KEY_ISO_Left_Tab) count - 1 else 1)) % count;
            self.focus = next + @intFromBool(grouped and next >= 1);
            if (self.focus == 1) self.scroll = 0 else if (self.focus >= 2) {
                const g = self.geometry(w, h);
                const cell = g.permission(self.focus - 2);
                self.scroll = std.math.clamp(g.scroll + @max(0, cell.y + cell.h - (g.box.h - 12)) + @min(0, cell.y - (52 + contentShift())), 0, fullHeight() - g.box.h);
            }
        } else if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_space) return self.activate() else if (sym == c.XKB_KEY_Down or sym == c.XKB_KEY_Page_Down) self.wheel(70, w, h) else if (sym == c.XKB_KEY_Up or sym == c.XKB_KEY_Page_Up) self.wheel(-70, w, h);
        return .none;
    }

    pub fn wheel(self: *State, delta: f64, w: i32, h: i32) void {
        self.scroll = Geometry.init(w, h, self.scroll + @as(f32, @floatCast(delta))).scroll;
    }

    pub fn draw(self: *State, cr: *c.cairo_t, w: i32, h: i32, mx: f64, my: f64, cfg: icon_theme.Config, io: std.Io) void {
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        @import("ui").cairo.setSource(cr, frame.backdropColor());
        c.cairo_paint(cr);
        self.drawWindow(cr, w, h, mx, my, cfg, io);
    }

    pub fn drawWindow(self: *State, ctx: anytype, w: i32, h: i32, mx: f64, my: f64, cfg: icon_theme.Config, io: std.Io) void {
        const cr: *c.cairo_t = @ptrCast(ctx);
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        const g = self.geometry(w, h);
        self.scroll = g.scroll;
        var layer = ui.Layer.begin(cr, g.box) orelse return;
        defer layer.finish();
        const r = &layer.renderer;
        var palette = theme.shellPalette();
        palette.fg = theme.global.window_fg;
        palette.font_size = ui.textSize();
        palette.button_font_size = ui.textSize();
        r.palette = palette;
        frame.paintWindowFrame(r, layer.local(), theme.global.app_toolbar);
        const metrics: chrome.Metrics = .{};
        const icon = icons.get(cfg, io, "text-x-generic", @intFromFloat(@as(f32, @floatFromInt(metrics.iconSize())) * ui.scaleOf(cr)));
        frame.paintWindowTitle(r, layer.local(), tr("Properties"), .view_list, if (icon) |im| .{ .pixels = im.pixels, .width = @intCast(im.size), .height = @intCast(im.size) } else null);
        const hover = self.hit(w, h, mx, my);
        button.paint(r, g.close, .{ .icon = .close, .variant = .chrome, .label = tr("Close") }, .{ .focused = self.keyboard_focus and self.focus == 0, .pointer = if (hover == 1) .hover else .idle });
        r.clip = .{ .x = 12, .y = 49 + contentShift(), .w = g.box.w - 24, .h = g.box.h - 59 - contentShift() };
        const s = g.scroll - contentShift();
        const grouped = self.selection.len != 0;
        const preview = if (grouped) null else self.preview orelse icons.get(cfg, io, if (self.isDirectory()) "folder" else "text-x-generic", @intFromFloat(44 * ui.scaleOf(cr)));
        var name_buf: [128]u8 = undefined;
        const name = if (grouped)
            i18n.fmt(&name_buf, tr("{count} selected items"), .{ .count = self.selection.len }) catch tr("Selected items")
        else
            std.fs.path.basename(self.path);
        card.paintIdentity(r, g.box.w, s, .{
            .image = if (preview) |im| .{ .pixels = im.pixels, .width = @intCast(im.size), .height = @intCast(im.size) } else null,
            .glyph = .view_list,
            .name = name,
            .kind = self.description,
        });
        if (!grouped) card.paintOpen(r, g.box.w, s, tr("Open"), self.keyboard_focus and self.focus == 1, hover == 2);
        var size_buf: [128]u8 = undefined;
        var disk_buf: [64]u8 = undefined;
        const sum = self.totals();
        const size_value = sizeText(&size_buf, sum.bytes, sum.state);
        var count_buf: [256]u8 = undefined;
        const size = if ((grouped or self.isDirectory()) and sum.state != .unknown)
            std.fmt.bufPrint(&count_buf, "{s} · {d} {s}, {d} {s}", .{ size_value, sum.files, tr("Files"), sum.dirs, tr("Folders") }) catch size_value
        else
            size_value;
        const on_disk = diskText(&disk_buf, sum.allocated, sum.state);
        var created_buf: [64]u8 = undefined;
        var modified_buf: [64]u8 = undefined;
        const fields = self.metadataValues(&created_buf, &modified_buf);
        const values = [_][]const u8{ size, on_disk, fields[0], fields[1], fields[2], fields[3], fields[4] };
        const labels = [_][]const u8{ tr("Size"), tr("On disk"), tr("Created"), tr("Modified"), tr("Location"), tr("Owner"), tr("Group") };
        card.paintFieldsEnabled(r, g.box.w, s, &labels, &values, if (grouped) 2 else labels.len);
        r.fillRect(24, 348 - s, g.box.w - 48, 1, .{ .color = theme.global.app_divider });
        r.drawText(24, 360 - s, 160, 28, .{ .content = tr("Permissions"), .font_size = ui.headingSize(), .weight = 600, .color = palette.fg });
        var mode_buf: [8]u8 = undefined;
        const mode = self.modeText(&mode_buf);
        var tint = palette.accent;
        tint[3] *= 0.2;
        r.fillRect(g.box.w - 86, 360 - s, 62, 28, .{ .color = tint, .radius = 8 });
        r.drawText(centeredTextX(g.box.w - 86, 62, mode, ui.textSize()), 360 - s, 62, 28, .{ .content = mode, .font_size = ui.textSize(), .weight = 600, .color = palette.fg });
        for ([_][]const u8{ tr("Owner"), tr("Group"), tr("Others") }, 0..) |label, i| {
            const cell = g.permission(i);
            r.drawText(centeredTextX(cell.x - 30, 78, label, ui.headingSize()), 391 - s, 78, 22, .{ .content = label, .font_size = ui.headingSize(), .color = palette.fg });
        }
        for ([_][]const u8{ tr("Read"), tr("Write"), tr("Execute") }, 0..) |label, row| {
            r.drawText(24, 412 + @as(f32, @floatFromInt(row)) * 34 - s, 90, 28, .{ .content = label, .font_size = ui.textSize(), .color = palette.fg });
        }
        const bits = self.modeBits();
        const can_edit = self.editable();
        for (0..9) |i| {
            const state = stateOfBit(bits, permissionIndex(i));
            checkbox.paint(r, g.permission(i), "", .{
                .checked = state == .on,
                .mixed = state == .mixed,
                .mixed_question = true,
                .focused = (self.keyboard_focus and self.focus == i + 2) or hover == i + 3,
                .disabled = !can_edit or self.permission_pending,
            });
        }
        var message_buf: [160]u8 = undefined;
        const message = self.permissionMessage(&message_buf, can_edit);
        r.drawText(24, 514 - s, g.box.w - 48, 20, .{ .content = message, .font_size = ui.statusSize(), .color = palette.fg });
        const strip = scrollbar.gutter(theme.global.scrollbar_width);
        if (scrollbar.Geometry.compute(.vertical, .{ .x = g.box.w - strip, .y = 54 + contentShift(), .w = strip, .h = g.box.h - 68 - contentShift() }, g.box.h - 58 - contentShift(), 546 - 58, g.scroll)) |bar|
            scrollbar.paint(r, scrollbar.look(bar, .{}, theme.global.scrollbar_width, palette));
    }

    fn permissionMessage(self: *const State, buf: []u8, can_edit: bool) []const u8 {
        if (self.permission_pending) return tr("Updating permissions…");
        if (self.permission_failures) |failed| {
            if (failed == 0) return tr("Permissions updated");
            return i18n.fmt(buf, tr("Could not change permissions for {failed} of {total} items"), .{ .failed = failed, .total = self.selection.len }) catch tr("Could not change permissions");
        }
        if (self.message.len != 0) return self.message;
        if (!self.permissions_allowed) return if (self.protected_home) tr("Permissions cannot be changed for this selection") else tr("Trash is read-only");
        if (can_edit) return "";
        if (self.selection.len != 0) return tr("Permissions cannot be changed for this selection");
        if (self.stat.st_mode & c.S_IFMT == c.S_IFLNK) return tr("Link permissions cannot be changed");
        return tr("Only the owner can change permissions");
    }
};

pub const TotalsState = enum { unknown, running, partial, exact };

/// "1.2 MB (1,234,567 bytes)"; "1.2 MB…" while a folder is added up; "≥ 1.2 MB"
/// when part of it could not be read.
fn sizeText(buf: *[128]u8, bytes: i64, state: TotalsState) []const u8 {
    var short_buf: [64]u8 = undefined;
    const short = formatSize(bytes, &short_buf);
    return switch (state) {
        .unknown => "—",
        .running => std.fmt.bufPrint(buf, "{s}…", .{short}) catch "—",
        .partial => std.fmt.bufPrint(buf, "≥ {s}", .{short}) catch "—",
        .exact => blk: {
            const count: u64 = @intCast(@max(0, bytes));
            break :blk i18n.fmt(buf, i18n.trn("{size} ({bytes} byte)", "{size} ({bytes} bytes)", count), .{ .size = short, .bytes = count }) catch "—";
        },
    };
}

fn diskText(buf: *[64]u8, bytes: i64, state: TotalsState) []const u8 {
    var short_buf: [64]u8 = undefined;
    const short = formatSize(bytes, &short_buf);
    return switch (state) {
        .unknown => "—",
        .running => std.fmt.bufPrint(buf, "{s}…", .{short}) catch "—",
        .partial => std.fmt.bufPrint(buf, "≥ {s}", .{short}) catch "—",
        .exact => std.fmt.bufPrint(buf, "{s}", .{short}) catch "—",
    };
}

pub fn permissionBit(index: usize) c.mode_t {
    return @as(c.mode_t, 1) << @as(std.math.Log2Int(c.mode_t), @intCast(8 - index));
}

fn toggledPermissions(mode: c.mode_t, index: usize) !c.mode_t {
    if (index >= 9) return error.InvalidPermission;
    return (mode & 0o7777) ^ permissionBit(index);
}

/// The service borrows the single dialog's pinned inode or opens a selected
/// name and verifies that it still names the inode described by the dialog.
pub fn changePermission(target: PermissionTarget, fd: ?c_int, index: usize, enabled: ?bool) PermissionResult {
    io_thread_guard.blocking("properties.changePermission");
    if (index >= 9) return .{ .failure = error.InvalidPermission };
    const identity = target.identity orelse return .{ .failure = error.StatFailed };
    const file = fd orelse c.open(target.path, c.O_PATH | c.O_NOFOLLOW | c.O_CLOEXEC);
    if (file < 0) return .{ .failure = error.OpenFailed };
    defer if (fd == null) {
        _ = c.close(file);
    };
    var st: c.struct_stat = undefined;
    if (c.fstat(file, &st) != 0) return .{ .failure = error.StatFailed };
    if (identity.device != st.st_dev or identity.inode != st.st_ino) return .{ .failure = error.Replaced };
    if (st.st_mode & c.S_IFMT == c.S_IFLNK) return .{ .mode = st.st_mode, .failure = error.Symlink };
    const uid = c.geteuid();
    if (uid != 0 and uid != st.st_uid) return .{ .mode = st.st_mode, .failure = error.NotOwner };

    const bit = permissionBit(index);
    const previous = st.st_mode & 0o7777;
    const next = if (enabled) |on| (if (on) previous | bit else previous & ~bit) else previous ^ bit;
    if (previous == next) return .{ .mode = st.st_mode };
    // chmod may silently clear setgid for an owner outside the file's group.
    if (previous & 0o2000 != 0 and uid != 0 and !inEffectiveGroups(st.st_gid))
        return .{ .mode = st.st_mode, .failure = error.ChmodFailed };
    var buf: [64]u8 = undefined;
    const pinned = std.fmt.bufPrintSentinel(&buf, "/proc/self/fd/{d}", .{file}, 0) catch unreachable;
    if (c.chmod(pinned, next) != 0) return .{ .mode = st.st_mode, .failure = error.ChmodFailed };
    if (c.fstat(file, &st) != 0) return .{ .changed = true, .failure = error.StatFailed };
    return .{
        .mode = st.st_mode,
        .changed = true,
        .failure = if (st.st_mode & 0o7777 == next) null else error.ChmodFailed,
    };
}

fn inEffectiveGroups(gid: c.gid_t) bool {
    if (gid == c.getegid()) return true;
    const count = c.getgroups(0, null);
    if (count <= 0) return false;
    const allocator = std.heap.page_allocator;
    const groups = allocator.alloc(c.gid_t, @intCast(count)) catch return false;
    defer allocator.free(groups);
    const read = c.getgroups(count, groups.ptr);
    return read > 0 and std.mem.indexOfScalar(c.gid_t, groups[0..@intCast(read)], gid) != null;
}

test "permission characters map to their corresponding Unix mode bits" {
    const expected = [_]c.mode_t{
        0o400, 0o200, 0o100,
        0o040, 0o020, 0o010,
        0o004, 0o002, 0o001,
    };

    for (expected, 0..) |bit, index| {
        try std.testing.expectEqual(bit, permissionBit(index));
    }
}

test "permission toggles enable and disable only the selected bit" {
    const initial: c.mode_t = 0o644;

    for (0..9) |index| {
        const bit = permissionBit(index);
        const enabled = try toggledPermissions(initial, index);
        try std.testing.expectEqual(initial ^ bit, enabled);

        const disabled = try toggledPermissions(enabled, index);
        try std.testing.expectEqual(initial, disabled);
    }
}

test "permission toggles preserve special mode bits" {
    const initial: c.mode_t = 0o7644;

    for (0..9) |index| {
        const result = try toggledPermissions(initial, index);
        try std.testing.expectEqual(@as(c.mode_t, 0o7000), result & 0o7000);
        try std.testing.expectEqual(initial ^ permissionBit(index), result);
    }
}

test "permission toggles reject invalid indices" {
    try std.testing.expectError(
        error.InvalidPermission,
        toggledPermissions(0o644, 9),
    );
}

/// Toggle one permission bit on the inode currently named by `path`.
/// O_PATH pins the inode, and the proc-fd path keeps chmod from following a
/// replacement symlink if the directory entry changes after it is opened.
pub fn togglePathPermission(path: []const u8, index: usize) !c.mode_t {
    io_thread_guard.blocking("properties.togglePathPermission");
    const allocator = std.heap.page_allocator;
    const owned = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(owned);

    const fd = c.open(owned, c.O_PATH | c.O_NOFOLLOW | c.O_CLOEXEC);
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);

    var st: c.struct_stat = undefined;
    if (c.fstat(fd, &st) != 0) return error.StatFailed;
    if (st.st_mode & c.S_IFMT == c.S_IFLNK) return error.Symlink;
    if (c.geteuid() != 0 and c.geteuid() != st.st_uid) return error.NotOwner;

    var buf: [64]u8 = undefined;
    const pinned = std.fmt.bufPrintSentinel(&buf, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable;
    const new_mode = try toggledPermissions(st.st_mode, index);
    if (c.chmod(pinned, new_mode) != 0) {
        return error.ChmodFailed;
    }
    if (c.fstat(fd, &st) != 0) return error.StatFailed;
    return st.st_mode;
}

fn date(timestamp: ?i64, buf: []u8) []const u8 {
    return @import("ui").value_format.dateTime(timestamp orelse return tr("Unavailable"), buf, @import("ui").value_format.time_format);
}

fn describe(a: std.mem.Allocator, path: [:0]const u8, mode: c.mode_t) ![]const u8 {
    const simple: ?[]const u8 = switch (mode & c.S_IFMT) {
        c.S_IFDIR => tr("Folder"),
        c.S_IFLNK => tr("Symbolic link"),
        c.S_IFIFO => tr("Named pipe"),
        c.S_IFSOCK => tr("Socket"),
        c.S_IFCHR, c.S_IFBLK => tr("Device"),
        else => null,
    };
    if (simple) |label| return a.dupe(u8, label);
    return mime_db.description(a, mime_db.guess(path));
}

fn contains(rect: Rect, x: f32, y: f32) bool {
    return x >= rect.x and y >= rect.y and x < rect.x + rect.w and y < rect.y + rect.h;
}


pub fn permissionError(err: anyerror) []const u8 {
    return switch (err) {
        error.NotOwner => tr("Only the owner can change permissions"),
        error.Symlink => tr("Symbolic link permissions cannot be changed"),
        error.OpenFailed => tr("Could not open file to change permissions"),
        error.StatFailed => tr("Could not read file permissions"),
        error.ChmodFailed => tr("Could not apply permission changes"),
        else => tr("Could not change permissions"),
    };
}


test "protected properties reject permission preparation" {
    var state: State = .{ .allocator = std.testing.allocator, .permissions_allowed = false, .protected_home = true };
    try std.testing.expect((try state.preparePermission(0)) == null);
    try std.testing.expect(!state.permission_pending);
}

test "permission preparation rejects invalid bits and duplicate requests" {
    var state: State = .{ .allocator = std.testing.allocator };
    state.stat.st_uid = c.geteuid();
    state.stat.st_mode = c.S_IFREG | 0o600;
    try std.testing.expect((try state.preparePermission(9)) == null);
    const targets = (try state.preparePermission(0)).?;
    defer state.allocator.free(targets);
    try std.testing.expect(state.permission_pending);
    try std.testing.expect((try state.preparePermission(0)) == null);
    state.applyPermissionResults(&.{.{ .mode = c.S_IFREG | 0o700, .changed = true }});
    try std.testing.expect(!state.permission_pending);
    try std.testing.expectEqual(@as(c.mode_t, c.S_IFREG | 0o700), state.stat.st_mode);
}

test "malformed permission completion clears pending without changing mode" {
    var state: State = .{ .allocator = std.testing.allocator, .permission_pending = true };
    state.stat.st_mode = c.S_IFREG | 0o600;
    state.applyPermissionResults(&.{});
    try std.testing.expect(!state.permission_pending);
    try std.testing.expectEqual(@as(c.mode_t, c.S_IFREG | 0o600), state.stat.st_mode);
}


test "permission identity mismatch rejects a different inode before chmod" {
    // Read-only fixture: deliberately mismatch the identity of an open directory.
    const fd = c.open("/", c.O_PATH | c.O_DIRECTORY | c.O_CLOEXEC);
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    var st: c.struct_stat = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.fstat(fd, &st));
    var identity = Identity.of(st);
    identity.inode +%= 1;
    const result = changePermission(.{ .path = "/", .identity = identity }, fd, 0, true);
    try std.testing.expectEqual(error.Replaced, result.failure.?);
    try std.testing.expect(!result.changed);
}

test "missing permission identity fails closed" {
    const result = changePermission(.{ .path = "/", .identity = null }, null, 0, true);
    try std.testing.expectEqual(error.StatFailed, result.failure.?);
    try std.testing.expect(!result.changed);
}
