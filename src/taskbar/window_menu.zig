//! Window actions and taskbar item menus. Input owns one menu across all outputs.
const i18n = @import("i18n");
const std = @import("std");
const wlr = @import("wlroots");
const sn = @import("../node.zig");
const Taskbar = @import("../Taskbar.zig");
const Toplevel = @import("../Toplevel.zig");
const Output = @import("../Output.zig");
const Dock = @import("../Dock.zig");
const Buffer = @import("../panel_buffer.zig").PanelBuffer;
const ui = @import("ui");
const interaction_surface = @import("ui").interaction_surface;
const glass = @import("../glass.zig");
const popup_style = @import("../popup_style.zig");
const material_scene = @import("../effects/material_scene.zig");
const DesktopMode = @import("config").loader.DesktopMode;
const gpa = @import("../main.zig").gpa;

pub const Menu = struct {
    bar: ?*Taskbar = null,
    output: ?*Output = null,
    dock: ?*Dock = null,
    shortcut: ?Dock.Shortcut = null,
    target: ?*Toplevel = null,
    /// The pinned app a dock button stands for, copied: the dock's own strings
    /// are replaced by a rebuild while the menu is open.
    pin_bytes: [512]u8 = undefined,
    pin_len: usize = 0,
    pinned: bool = false,
    node: ?*sn.Buffer = null,
    glass_effect: ?*glass.Effect = null,
    material: material_scene.Material = .{},
    box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    selected: ?usize = null,
    close_hover: ?usize = null,
    window_ids: []u64 = &.{},
    first_row: usize = 0,
    visible_rows: usize = 0,
    picker_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    picker_root: ui.layout.Widget = .{ .kind = .container },
    tray_menu: TrayMenu = .none,
    anchor_x: i32 = 0,
    /// The rows, fixed when the menu opens.
    rows: [max_rows]Action = undefined,
    row_count: usize = 0,
    /// Pointer position in menu-local logical coordinates, refreshed by
    /// every motion while the menu is open. Drives the shared proximity
    /// glow; keyboard navigation never touches it.
    pointer: ?[2]f32 = null,
    hover_paint: popup_style.HoverPaint = .{},
    /// Glow state for the rows and close buttons of the last paint,
    /// recorded in paint order. `close` resets the whole menu, so a
    /// reopen starts without stale proximity.
    glow: [128]interaction_surface.GlowEntry = @splat(.{}),
    glow_count: usize = 0,

    const TrayMenu = union(enum) { none, sources: usize, desktop_mode, capture_folders };
    const padding = 6;
    const row_height = 32;
    const separator = 7;
    const max_rows = 8;
    const Action = union(enum) {
        /// This window only, as Super+Ctrl+V.
        float_window,
        tile_window,
        /// A choice saved for the window's app (`auto_tiling.applyAppChoice`).
        always_float_app,
        always_tile_app,
        forget_app,
        /// Checked while the window is Always on Top (`window_stacking.zig`).
        always_on_top,
        close,
        force_close,
        remove,
        unpin,
        desktop_mode: DesktopMode,
        capture_folder: @import("../capture/folders.zig").Kind,

        fn label(action: Action) []const u8 {
            return switch (action) {
                .float_window => i18n.tr("Float"),
                .tile_window => i18n.tr("Tile"),
                .always_float_app => i18n.tr("Always float this app"),
                .always_tile_app => i18n.tr("Always tile this app"),
                .forget_app => i18n.tr("Forget choice for this app"),
                .always_on_top => i18n.tr("Always on Top"),
                .close => i18n.tr("Close"),
                .force_close => i18n.tr("Force Close"),
                .remove => i18n.tr("Remove from dock"),
                .unpin => i18n.tr("Unpin from dock"),
                .capture_folder => |kind| switch (kind) {
                    .screenshots => i18n.tr("Open screenshots folder"),
                    .recordings => i18n.tr("Open recordings folder"),
                },
                .desktop_mode => |mode| switch (mode) {
                    .classic => i18n.tr("Classic"),
                    .canvas => i18n.tr("Canvas"),
                    .tiling => i18n.tr("Tiling"),
                    .scrolling => i18n.tr("Scrolling"),
                },
            };
        }
    };

    fn actions(self: *const Menu) []const Action {
        return self.rows[0..self.row_count];
    }

    fn add(self: *Menu, action: Action) void {
        if (self.row_count == max_rows) return;
        self.rows[self.row_count] = action;
        self.row_count += 1;
    }

    fn fillRows(self: *Menu) void {
        self.row_count = 0;
        if (self.tray_menu == .capture_folders) {
            const folders = &self.output.?.server.capture_folders;
            for ([_]@import("../capture/folders.zig").Kind{ .screenshots, .recordings }) |kind| {
                if (folders.folder(kind) != null) self.add(.{ .capture_folder = kind });
            }
            return;
        }
        if (self.tray_menu == .desktop_mode) {
            for ([_]DesktopMode{ .classic, .canvas, .tiling, .scrolling }) |mode| self.add(.{ .desktop_mode = mode });
            return;
        }
        if (self.target) |top| self.addFloatingRows(top);
        if (self.target) |top| if (top.backend != .placeholder and !top.server.greeter_mode) self.add(.always_on_top);
        if (self.target != null) {
            self.add(.close);
            self.add(.force_close);
        }
        if (self.pinned) {
            self.add(.unpin);
        } else if (self.shortcut != null and self.dock != null) {
            // Only a shortcut can be removed; a running app always stays.
            self.add(.remove);
        }
    }

    /// Floating rows, where the window's workspace tiles. Dialogs and
    /// fixed-size windows cannot tile, so they get no Float/Tile row.
    fn addFloatingRows(self: *Menu, top: *Toplevel) void {
        const tiling = @import("../auto_tiling.zig");
        const spaces = &top.server.world.workspaces;
        if (!spaces.active or top.workspace_id == 0 or !spaces.tiles(top.workspace_id)) return;
        if (tiling.canToggleFloating(top)) self.add(if (tiling.floatsNow(top)) .tile_window else .float_window);
        if (top.appId().len == 0 or top.server.greeter_mode) return;
        const saved = tiling.savedChoice(top);
        self.add(if (saved orelse false) .always_tile_app else .always_float_app);
        if (saved != null) self.add(.forget_app);
    }

    fn hasFloatingRows(self: *const Menu) bool {
        for (self.actions()) |action| switch (action) {
            .float_window, .tile_window, .always_float_app, .always_tile_app, .forget_app => return true,
            else => {},
        };
        return false;
    }

    pub fn open(self: *Menu, bar: *Taskbar, target: *Toplevel, x: i32) void {
        const output = Output.fromWlr(bar.wlr_output) orelse return;
        const anchor = @import("preview.zig").chipBox(bar, target);
        const y = if (anchor) |box| box.y + @divTrunc(box.height, 2) else bar.box.y;
        self.openOn(output, bar, null, target, null, null, x, y, &.{}, .none);
    }

    /// The window menu of a titlebar, under `anchor` (its app icon, in
    /// layout coordinates); above it when there is no room below.
    pub fn openWindow(self: *Menu, output: *Output, target: *Toplevel, anchor: wlr.Box) void {
        self.openOn(output, null, null, target, null, null, anchor.x, 0, &.{}, .none);
        if (self.node == null) return;
        const bounds = output.dockAreaBox();
        var y = anchor.y + anchor.height + 4;
        if (y + self.box.height > bounds.y + bounds.height) y = anchor.y - self.box.height - 4;
        self.box.x = std.math.clamp(anchor.x, bounds.x, @max(bounds.x, bounds.x + bounds.width - self.box.width));
        self.box.y = std.math.clamp(y, bounds.y, @max(bounds.y, bounds.y + bounds.height - self.box.height));
        self.paint();
    }

    pub fn openDesktopMode(self: *Menu, bar: *Taskbar) void {
        const output = Output.fromWlr(bar.wlr_output) orelse return;
        const box = bar.itemBox(.desktop_mode) orelse return;
        self.openOn(output, bar, null, null, null, null, box.x + @divTrunc(box.width, 2), box.y + @divTrunc(box.height, 2), &.{}, .desktop_mode);
    }

    pub fn desktopModeChanged(self: *Menu) void {
        if (self.tray_menu == .desktop_mode) self.paint();
    }

    pub fn openCaptureFolders(self: *Menu, bar: *Taskbar) void {
        if (!bar.server.capture_folders.present()) return;
        const output = Output.fromWlr(bar.wlr_output) orelse return;
        if (self.tray_menu == .capture_folders and self.node != null and self.bar == bar) {
            self.close();
            return;
        }
        const anchor = bar.itemBox(.capture_folders) orelse return;
        self.openOn(output, bar, null, null, null, null, anchor.x + @divTrunc(anchor.width, 2), anchor.y + @divTrunc(anchor.height, 2), &.{}, .capture_folders);
    }

    /// Row count can change while a capture completes. Retire stale menu geometry.
    pub fn captureFoldersChanged(self: *Menu) void {
        if (self.tray_menu == .capture_folders and self.node != null) self.close();
    }

    /// The input sources, anchored above (or below) the taskbar item at `x`.
    pub fn openSources(self: *Menu, bar: *Taskbar, x: i32) void {
        const sources = bar.server.input_sources orelse return;
        const output = Output.fromWlr(bar.wlr_output) orelse return;
        if (self.tray_menu == .sources and self.node != null and self.bar == bar) {
            self.close();
            return;
        }
        const anchor = bar.itemBox(.input_source) orelse return;
        self.openOn(output, bar, null, null, null, null, x + @divTrunc(Taskbar.trayHit(), 2), anchor.y + @divTrunc(anchor.height, 2), &.{}, .{ .sources = sources.sources().len });
        self.anchor_x = x;
    }

    /// The list or the active source changed while it is open.
    pub fn sourcesChanged(self: *Menu) void {
        if (self.tray_menu != .sources or self.node == null) return;
        const bar = self.bar orelse return;
        const count = if (bar.server.input_sources) |sources| sources.sources().len else 0;
        if (count != self.tray_menu.sources) {
            // A new height; open again in place, keeping the keyboard selection.
            const selected = self.selected;
            const x = self.anchor_x;
            self.close();
            self.openSources(bar, x);
            if (selected) |i| if (i < self.itemCount()) {
                self.selected = i;
                self.paint();
            };
            return;
        }
        self.paint();
    }

    pub fn openDock(self: *Menu, dock: *Dock, target: ?*Toplevel, shortcut: ?Dock.Shortcut, pin: ?[]const u8, x: i32, y: i32) void {
        self.openOn(dock.output orelse return, null, dock, target, shortcut, pin, x, y, &.{}, .none);
    }

    pub fn openDockWindows(self: *Menu, dock: *Dock, ids: []const u64, shortcut: ?Dock.Shortcut, x: i32, y: i32) void {
        self.openOn(dock.output orelse return, null, dock, null, shortcut, null, x, y, ids, .none);
    }

    fn openOn(self: *Menu, output: *Output, bar: ?*Taskbar, dock: ?*Dock, target: ?*Toplevel, shortcut: ?Dock.Shortcut, pin: ?[]const u8, x: i32, pointer_y: i32, ids: []const u64, tray_menu: TrayMenu) void {
        self.close();
        self.tray_menu = tray_menu;
        const server = output.server;
        @import("preview.zig").closeAll(server);
        const input = &server.input;
        if (input.open_start_menu) |other| if (Output.fromWlr(other.wlr_output)) |out| out.closeStartMenu();
        if (input.open_power_menu) |other| if (Output.fromWlr(other.wlr_output)) |out| out.closePowerMenu();
        if (input.open_wifi) |other| other.output.closeWifi();
        if (input.open_transfers) |other| other.output.closeTransfers();
        if (input.open_battery) |other| other.output.closeBattery();
        if (input.open_calendar) |other| other.output.closeCalendar();
        if (server.tray) |tray| tray.closeMenu();
        const bounds = if (bar != null and dock == null) output.taskbarPopupBounds() else output.dockAreaBox();
        self.node = server.overlay_tree.createSceneBuffer(null) catch return;
        if (ids.len > 0) self.window_ids = gpa.dupe(u64, ids) catch {
            self.close();
            return;
        };
        self.bar = bar;
        self.output = output;
        self.dock = dock;
        self.shortcut = shortcut;
        self.target = target;
        if (pin) |id| {
            self.pin_len = @min(id.len, self.pin_bytes.len);
            @memcpy(self.pin_bytes[0..self.pin_len], id[0..self.pin_len]);
            self.pinned = true;
        }
        self.fillRows();
        const natural_width: i32 = if (ids.len > 0) 360 else if (tray_menu == .sources or tray_menu == .capture_folders) 280 else if (self.hasFloatingRows()) 248 else 216;
        const width = @min(natural_width, bounds.width);
        const available_height = if (dock) |owner| switch (owner.position) {
            .top => bounds.y + bounds.height - owner.box.y - owner.box.height - 4,
            .bottom => owner.box.y - bounds.y - 4,
            .left, .right => bounds.height,
        } else bounds.height;
        const capacity: usize = @intCast(@max(1, @divTrunc(available_height - 2 * padding + self.rowGap(), self.rowHeight() + self.rowGap())));
        self.visible_rows = if (ids.len > 0) @min(self.itemCount(), capacity) else self.itemCount();
        const count: i32 = @intCast(self.visible_rows);
        const height = padding * 2 + self.rowHeight() * count + self.rowGap() * (count - 1);
        var menu_x = if (ids.len > 0 or tray_menu != .none) x - @divTrunc(width, 2) else x;
        var y = output.taskbarPopupY(height, 4);
        if (dock) |owner| switch (owner.position) {
            .top => y = owner.box.y + owner.box.height + 4,
            .bottom => y = owner.box.y - height - 4,
            .left => {
                menu_x = owner.box.x + owner.box.width + 4;
                y = pointer_y;
            },
            .right => {
                menu_x = owner.box.x - width - 4;
                y = pointer_y;
            },
        };
        self.box = .{
            .x = std.math.clamp(menu_x, bounds.x, bounds.x + bounds.width - width),
            .y = std.math.clamp(y, bounds.y, @max(bounds.y, bounds.y + bounds.height - height)),
            .width = width,
            .height = height,
        };
        if (bar != null and dock == null) self.box = output.sideTaskbarPopup(pointer_y, width, height, 4) orelse self.box;
        if (bar) |taskbar| taskbar.pointerLeave();
        if (dock) |owner| owner.leave();
        input.hovered_taskbar = null;
        input.seat.pointerClearFocus();
        input.setDefaultCursor();
        input.pointer_constraints.sync();
        self.paint();
    }

    pub fn close(self: *Menu) void {
        const was_sources = self.tray_menu == .sources and self.node != null;
        const bar = self.bar;
        self.material.release();
        glass.Effect.detach(self.glass_effect);
        if (self.node) |node| node.node.destroy();
        gpa.free(self.window_ids);
        self.picker_arena.deinit();
        self.* = .{};
        if (was_sources) if (bar) |taskbar| {
            taskbar.tray_dirty[@backingInt(Taskbar.TrayKind.input_source)] = true;
            taskbar.markDirty(Taskbar.paint_tray);
            taskbar.wlr_output.scheduleFrame();
        };
    }

    pub fn references(self: *const Menu, top: *Toplevel) bool {
        return self.target == top or std.mem.indexOfScalar(u64, self.window_ids, top.id) != null;
    }

    pub fn iconsReady(self: *Menu) void {
        if (self.node != null and self.window_ids.len > 0) self.paint();
    }

    fn rowHeight(self: *const Menu) i32 {
        return if (self.window_ids.len > 0) 40 else row_height;
    }

    fn rowGap(self: *const Menu) i32 {
        return if (self.window_ids.len > 0 or self.tray_menu != .none) 2 else separator;
    }

    fn itemCount(self: *const Menu) usize {
        if (self.tray_menu == .sources) return self.tray_menu.sources + 1;
        return if (self.window_ids.len > 0) self.window_ids.len else self.actions().len;
    }

    fn rowY(self: *const Menu, index: usize) i32 {
        return padding + @as(i32, @intCast(index - self.first_row)) * (self.rowHeight() + self.rowGap());
    }

    fn hit(self: *const Menu, x: f64, y: f64) ?usize {
        const lx = x - @as(f64, @floatFromInt(self.box.x));
        const ly = y - @as(f64, @floatFromInt(self.box.y));
        if (lx < padding or lx >= @as(f64, @floatFromInt(self.box.width - padding))) return null;
        for (self.first_row..self.first_row + self.visible_rows) |i| {
            const top: f64 = @floatFromInt(self.rowY(i));
            if (ly >= top and ly < top + @as(f64, @floatFromInt(self.rowHeight()))) return i;
        }
        return null;
    }

    pub fn motion(self: *Menu, x: f64, y: f64) void {
        const next = self.hit(x, y);
        const close_hover = if (self.closeButtonAt(x, y)) |button| button.kind.button.id else null;
        self.pointer = .{
            @floatCast(x - @as(f64, @floatFromInt(self.box.x))),
            @floatCast(y - @as(f64, @floatFromInt(self.box.y))),
        };
        // Proximity follows every motion, not only row and close-button
        // transitions: samples compare equal beyond glow reach, so distant
        // or stationary pointers still request nothing.
        if (self.selected == next and self.close_hover == close_hover and !self.glowMoved()) return;
        self.selected = next;
        self.close_hover = close_hover;
        if (self.output) |output| self.hover_paint.request(output);
    }

    pub fn paintHover(self: *Menu, output: *Output) void {
        if (self.output == output and self.hover_paint.pending) self.paint();
    }

    fn glowMoved(self: *Menu) bool {
        return interaction_surface.resampleGlow(self.glow[0..self.glow_count], self.pointer);
    }

    /// Records one control's glow surface in paint order and samples it
    /// against the stored pointer.
    fn glowSample(self: *Menu, rect: interaction_surface.Rect) interaction_surface.ProximitySample {
        if (self.glow_count == self.glow.len) return interaction_surface.inactive_sample;
        const entry = &self.glow[self.glow_count];
        entry.rect = rect;
        entry.enabled = true;
        self.glow_count += 1;
        return interaction_surface.glowEntrySample(entry, self.pointer);
    }

    fn closeButtonAt(self: *Menu, x: f64, y: f64) ?*ui.layout.Widget {
        if (self.window_ids.len == 0) return null;
        const widget = ui.input.hitTest(&self.picker_root, @floatCast(x - @as(f64, @floatFromInt(self.box.x))), @floatCast(y - @as(f64, @floatFromInt(self.box.y)))) orelse return null;
        return if (widget.kind == .button) widget else null;
    }

    fn closeWindow(owner: ?*anyopaque, index: usize) void {
        const self: *Menu = @ptrCast(@alignCast(owner orelse return));
        const top = self.findWindow(self.window_ids[index]);
        // Shell windows can destroy themselves synchronously when closed.
        self.close();
        if (top) |window| window.closeWindow();
    }

    pub fn press(self: *Menu, x: f64, y: f64, button: u32) void {
        if (x < @as(f64, @floatFromInt(self.box.x)) or x >= @as(f64, @floatFromInt(self.box.x + self.box.width)) or
            y < @as(f64, @floatFromInt(self.box.y)) or y >= @as(f64, @floatFromInt(self.box.y + self.box.height)))
        {
            self.close();
            return;
        }
        if (button != 0x110) return;
        if (self.closeButtonAt(x, y)) |close_button| {
            ui.widgets.button.press(close_button);
            return;
        }
        self.selected = self.hit(x, y);
        self.activate();
    }

    pub fn key(self: *Menu, sym: u32) void {
        switch (sym) {
            0xff1b => self.close(), // Escape
            0xff0d, 0xff8d, 0x20 => self.activate(), // Return, keypad Enter, Space
            0xff52, 0xff54 => { // Up / Down skip the separator.
                self.close_hover = null;
                const count = self.itemCount();
                self.selected = if (self.selected) |i| (i + if (sym == 0xff54) @as(usize, 1) else count - 1) % count else if (sym == 0xff54) 0 else count - 1;
                if (self.selected.? < self.first_row) self.first_row = self.selected.?;
                if (self.selected.? >= self.first_row + self.visible_rows) self.first_row = self.selected.? + 1 - self.visible_rows;
                self.paint();
            },
            else => {},
        }
    }

    pub fn scroll(self: *Menu, delta: f32) void {
        if (self.window_ids.len == 0 or delta == 0) return;
        const next = if (delta > 0) @min(self.first_row + 1, self.itemCount() - self.visible_rows) else self.first_row -| 1;
        if (next == self.first_row) return;
        self.first_row = next;
        self.selected = null;
        self.close_hover = null;
        self.paint();
    }

    fn findWindow(self: *const Menu, id: u64) ?*Toplevel {
        const output = self.output orelse return null;
        var iterator = output.server.world.toplevels.iterator(.forward);
        while (iterator.next()) |top| if (top.id == id and top.in_world and !top.backend_gone and !top.closing) return top;
        return null;
    }

    fn activate(self: *Menu) void {
        const index = self.selected orelse return;
        if (self.tray_menu == .sources) {
            const output = self.output.?;
            const count = self.tray_menu.sources;
            self.close();
            if (index < count) {
                if (output.server.input_sources) |sources| _ = sources.select(index);
            } else output.openInputSettings();
            return;
        }
        if (self.window_ids.len > 0) {
            const top = self.findWindow(self.window_ids[index]);
            const output = self.output.?;
            // Closing the menu precedes focus callbacks and any dock rebuild.
            self.close();
            if (top) |window| {
                if (window.minimized) window.restore() else output.server.world.focus(window);
                output.server.world.navigateTo(window, output);
            }
            return;
        }
        const action = self.actions()[index];
        const server = self.output.?.server;
        const target = self.target;
        const dock = self.dock;
        const shortcut = self.shortcut;
        const pin_bytes = self.pin_bytes;
        const pin = pin_bytes[0..self.pin_len];
        // Shell windows can destroy themselves synchronously when closed.
        self.close();
        switch (action) {
            .float_window, .tile_window => if (target) |window| @import("../auto_tiling.zig").execute(server, window, .toggle_floating),
            .always_float_app => if (target) |window| @import("../auto_tiling.zig").applyAppChoice(server, window, .always_float),
            .always_tile_app => if (target) |window| @import("../auto_tiling.zig").applyAppChoice(server, window, .always_tile),
            .forget_app => if (target) |window| @import("../auto_tiling.zig").applyAppChoice(server, window, .forget),
            .always_on_top => if (target) |window| @import("../window_stacking.zig").toggle(window),
            .close => if (target) |window| window.closeWindow(),
            .force_close => if (target) |window| window.forceClose(),
            .remove => if (dock) |owner| if (shortcut) |entry| owner.removeShortcut(entry),
            .unpin => if (dock) |owner| owner.unpinApp(pin),
            .desktop_mode => |mode| @import("../effects/desktop_cube.zig").choose(server, mode),
            .capture_folder => |kind| @import("../capture/folders.zig").open(server, kind),
        }
    }

    fn paint(self: *Menu) void {
        self.hover_paint.pending = false;
        const output = self.output orelse return;
        const node = self.node orelse return;
        self.glow_count = 0;
        const scale = output.wlr_output.scale;
        const buf = Buffer.create(self.box.width, self.box.height, scale) catch return;
        defer buf.base.drop();
        var renderer = ui.paint.Renderer.init(buf.pixels, buf.width, buf.height, scale);
        const picker = self.window_ids.len > 0 or self.tray_menu == .desktop_mode;
        const palette = if (picker) ui.theme.shellPalette() else ui.theme.global;
        renderer.palette = palette;
        const width: f32 = @floatFromInt(self.box.width);
        const surface: popup_style.Surface = if (material_scene.frosted(output.server)) |look|
            .{ .material = true, .blur = look.blur }
        else
            .{ .projected = true, .alpha = 1 };
        renderer.palette = ui.theme.global;
        popup_style.background(&renderer, buf, width, @floatFromInt(self.box.height), 0, 0, false, surface);
        renderer.palette = palette;
        if (self.tray_menu == .capture_folders) self.paintCaptureFolders(&renderer) else if (self.tray_menu == .sources) self.paintSources(&renderer) else if (self.window_ids.len > 0) self.paintWindows(&renderer) else for (self.actions(), 0..) |action, i| {
            const y: f32 = @floatFromInt(self.rowY(i));
            const checked = switch (action) {
                .desktop_mode => |mode| mode == output.server.world.workspaces.mode,
                .always_on_top => if (self.target) |window| @import("../window_stacking.zig").alwaysOnTop(window) else false,
                else => false,
            };
            if (i > 0 and self.tray_menu == .none) renderer.fillRect(12, y - 4, @max(0, width - 24), 1, .{ .color = palette.border_soft });
            const row_rect: interaction_surface.Rect = .{
                .x = padding,
                .y = y,
                .w = @max(0, width - 2 * padding),
                .h = row_height,
            };
            const sample = self.glowSample(row_rect);
            const row: ui.layout.Widget = .{
                // A chosen mode reads as the selected row; a toggle only shows its check.
                .kind = .{ .row = .{ .state = if (self.selected == i) .hover else .idle, .selected = checked and action == .desktop_mode } },
                .computed_x = padding,
                .computed_y = y,
                .computed_width = @max(0, width - 2 * padding),
                .computed_height = row_height,
                .proximity = .{
                    .rect = .{ .x = row_rect.x, .y = row_rect.y, .w = row_rect.w, .h = row_rect.h },
                    .distance = sample.distance,
                    .x = sample.x,
                    .y = sample.y,
                },
            };
            ui.paint.paint(&row, &renderer);
            const label_insets: f32 = if (action == .desktop_mode or action == .always_on_top) 58 else 36;
            renderer.drawText(18, y, @max(0, width - label_insets), row_height, .{ .content = action.label(), .font_size = palette.font_size, .color = if (action == .force_close) palette.danger else palette.window_fg });
            if (checked) renderer.drawIcon(width - 34, y + 8, 16, 16, .{ .id = .checkmark, .color = palette.accent });
        }
        node.setBuffer(&buf.base);
        node.setDestSize(self.box.width, self.box.height);
        node.setFilterMode(.bilinear);
        node.node.setPosition(self.box.x, self.box.y);
        node.node.raiseToTop();
        popup_style.configureGlass(&self.glass_effect, output.server.glass_engine, node, 1, surface);
        const tokens = ui.theme.global;
        self.material.sync(output, node, .{
            .forced_frosted = true,
            .final = self.box,
            .radius = tokens.popup_radius,
            .fill = tokens.popup_bg orelse tokens.window_bg,
        });
    }

    /// A row for each successful capture kind, with a stable semantic name.
    fn paintCaptureFolders(self: *Menu, renderer: *ui.paint.Renderer) void {
        self.picker_root = .{ .kind = .container };
        _ = self.picker_arena.reset(.retain_capacity);
        const rows = self.picker_arena.allocator().alloc(ui.layout.Widget, self.actions().len) catch return;
        const width: f32 = @floatFromInt(self.box.width);
        const palette = ui.theme.global;
        for (rows, self.actions(), 0..) |*row, action, index| {
            const y: f32 = @floatFromInt(self.rowY(index));
            const row_rect: interaction_surface.Rect = .{ .x = padding, .y = y, .w = @max(0, width - 2 * padding), .h = row_height };
            const sample = self.glowSample(row_rect);
            row.* = .{
                .name = @tagName(action.capture_folder),
                .kind = .{ .row = .{ .state = if (self.selected == index) .hover else .idle } },
                .computed_x = padding,
                .computed_y = y,
                .computed_width = row_rect.w,
                .computed_height = row_height,
                .proximity = .{ .rect = .{ .x = row_rect.x, .y = row_rect.y, .w = row_rect.w, .h = row_rect.h }, .distance = sample.distance, .x = sample.x, .y = sample.y },
            };
            ui.paint.paint(row, renderer);
            renderer.drawIcon(18, y + 8, 16, 16, .{ .id = .folder, .color = palette.window_fg });
            renderer.drawText(44, y, @max(0, width - 60), row_height, .{ .content = action.label(), .font_size = palette.font_size, .color = palette.window_fg });
        }
        self.picker_root = .{ .kind = .container, .computed_width = width, .computed_height = @floatFromInt(self.box.height), .children = rows };
    }

    /// One row per source: its indicator text in a small badge, its name and a
    /// check on the active one; then a row that opens Settings → Input. Named
    /// rows also serve IPC (`input_sources` panel).
    fn paintSources(self: *Menu, renderer: *ui.paint.Renderer) void {
        self.picker_root = .{ .kind = .container };
        _ = self.picker_arena.reset(.retain_capacity);
        const a = self.picker_arena.allocator();
        const output = self.output.?;
        const manager = output.server.input_sources orelse return;
        const list = manager.sources();
        const count = @min(list.len, self.tray_menu.sources);
        const active = manager.activeIndex();
        const tokens = ui.theme.global;
        const width: f32 = @floatFromInt(self.box.width);
        const rows = a.alloc(ui.layout.Widget, count + 1) catch return;
        for (rows, 0..) |*row, index| {
            const y: f32 = @floatFromInt(self.rowY(index));
            const is_source = index < count;
            const row_rect: interaction_surface.Rect = .{
                .x = padding,
                .y = y,
                .w = @max(0, width - 2 * padding),
                .h = row_height,
            };
            const sample = self.glowSample(row_rect);
            row.* = .{
                .name = if (is_source) std.fmt.allocPrint(a, "source_{d}", .{index}) catch return else "input_settings",
                .kind = .{ .row = .{ .state = if (self.selected == index) .hover else .idle, .selected = is_source and active == index } },
                .computed_x = padding,
                .computed_y = y,
                .computed_width = @max(0, width - 2 * padding),
                .computed_height = row_height,
                .proximity = .{
                    .rect = .{ .x = row_rect.x, .y = row_rect.y, .w = row_rect.w, .h = row_rect.h },
                    .distance = sample.distance,
                    .x = sample.x,
                    .y = sample.y,
                },
            };
            if (index == count and count > 0) renderer.fillRect(12, y - 1, @max(0, width - 24), 1, .{ .color = tokens.border_soft });
            ui.paint.paint(row, renderer);
            if (!is_source) {
                renderer.drawIcon(18, y + 8, 16, 16, .{ .id = .settings, .color = tokens.window_fg });
                renderer.drawText(44, y, @max(0, width - 60), row_height, .{ .content = i18n.tr("Input settings…"), .font_size = tokens.font_size, .color = tokens.window_fg });
                continue;
            }
            const source = list[index];
            renderer.fillRect(16, y + 6, 36, row_height - 12, .{ .color = tokens.surface_hover, .radius = 5 });
            const label_w: f32 = @floatFromInt(ui.text.measureWidth(source.label, .manrope_heavy, tokens.font_size - 1, output.wlr_output.scale) catch 0);
            renderer.drawText(16 + @max(0, (36 - label_w) / 2), y, 36, row_height, .{ .content = source.label, .font_size = tokens.font_size - 1, .weight = 700, .color = tokens.window_fg });
            const dim = source.kind == .fcitx and !manager.fcitxRunning();
            renderer.drawText(62, y, @max(0, width - 100), row_height, .{ .content = source.name, .font_size = tokens.font_size, .color = if (dim) tokens.dim else tokens.window_fg });
            if (active == index) renderer.drawIcon(width - 34, y + 8, 16, 16, .{ .id = .checkmark, .color = tokens.accent });
        }
        self.picker_root = .{ .kind = .container, .computed_width = width, .computed_height = @floatFromInt(self.box.height), .children = rows };
    }

    fn paintWindows(self: *Menu, renderer: *ui.paint.Renderer) void {
        self.picker_root = .{ .kind = .container };
        _ = self.picker_arena.reset(.retain_capacity);
        const a = self.picker_arena.allocator();
        const rows = a.alloc(ui.layout.Widget, self.visible_rows) catch return;
        const output = self.output.?;
        const palette = ui.theme.shellPalette();
        const width: f32 = @floatFromInt(self.box.width);
        const focused = @import("../ipc/handlers.zig").findFocusedToplevel(output.server);
        for (rows, self.first_row..) |*row, index| {
            const top = self.findWindow(self.window_ids[index]) orelse {
                row.* = .{ .kind = .container };
                continue;
            };
            const y: f32 = @floatFromInt(self.rowY(index));
            const children = a.alloc(ui.layout.Widget, 2) catch return;
            const close_x = @max(padding, width - padding - 32);
            const button_sample = self.glowSample(.{ .x = close_x, .y = y + 6, .w = 28, .h = 28 });
            children[0] = .{
                .kind = .{ .text = .{ .content = a.dupe(u8, top.title()) catch return, .font_size = palette.font_size, .weight = 600, .color = palette.window_fg } },
                .computed_x = 50,
                .computed_y = y,
                .computed_width = @max(0, close_x - 58),
                .computed_height = 40,
            };
            children[1] = .{
                .name = std.fmt.allocPrint(a, "close_window_{d}", .{top.id}) catch return,
                .kind = .{ .button = .{
                    .variant = .chrome,
                    .size = .sm,
                    .label = i18n.tr("Close window"),
                    .icon = .close,
                    .state = if (self.close_hover == index) .hover else .idle,
                    .owner = self,
                    .id = index,
                    .on_click = closeWindow,
                    .proximity_distance = button_sample.distance,
                    .proximity_x = button_sample.x,
                    .proximity_y = button_sample.y,
                } },
                .computed_x = close_x,
                .computed_y = y + 6,
                .computed_width = 28,
                .computed_height = 28,
            };
            const row_rect: interaction_surface.Rect = .{
                .x = padding,
                .y = y,
                .w = @max(0, width - 2 * padding),
                .h = 40,
            };
            const row_sample = self.glowSample(row_rect);
            row.* = .{
                .name = std.fmt.allocPrint(a, "window_{d}", .{top.id}) catch return,
                .kind = .{ .row = .{ .state = if (self.selected == index) .hover else .idle, .selected = top == focused } },
                .computed_x = padding,
                .computed_y = y,
                .computed_width = @max(0, width - 2 * padding),
                .computed_height = 40,
                .children = children,
                .proximity = .{
                    .rect = .{ .x = row_rect.x, .y = row_rect.y, .w = row_rect.w, .h = row_rect.h },
                    .distance = row_sample.distance,
                    .x = row_sample.x,
                    .y = row_sample.y,
                },
            };
            ui.paint.paint(row, renderer);
            const lookup = output.server.iconLookup(top.appId(), @intFromFloat(@ceil(24 * output.wlr_output.scale)));
            if (lookup == .ready) {
                const icon = lookup.ready;
                renderer.drawImageSmooth(18, y + 8, 24, 24, 0, .{ .pixels = icon.pixels, .width = icon.size, .height = icon.size });
            } else renderer.drawIcon(18, y + 8, 24, 24, .{ .id = if (self.shortcut) |shortcut| switch (shortcut) {
                .files => .folder,
                .terminal => .terminal,
                .settings => .settings,
                else => .document,
            } else .document, .color = palette.window_fg });
        }
        self.picker_root = .{ .kind = .container, .computed_width = width, .computed_height = @floatFromInt(self.box.height), .children = rows };
        if (self.first_row > 0) renderer.drawIcon(width / 2 - 5, 1, 10, 5, .{ .id = .chevron_up, .color = palette.window_fg });
        if (self.first_row + self.visible_rows < self.window_ids.len) renderer.drawIcon(width / 2 - 5, @floatFromInt(self.box.height - 6), 10, 5, .{ .id = .chevron_down, .color = palette.window_fg });
    }
};

test "window menu glow follows rows and close buttons and resets on close" {
    var menu: Menu = .{};
    menu.box = .{ .x = 100, .y = 200, .width = 216, .height = 88 };
    // Paint order for one window row: its close button, then the row.
    menu.pointer = .{ 40, 30 };
    _ = menu.glowSample(.{ .x = 184, .y = 12, .w = 28, .h = 28 });
    _ = menu.glowSample(.{ .x = 6, .y = 6, .w = 204, .h = 40 });

    // The paint just sampled this position: nothing more to do.
    try std.testing.expect(!menu.glowMoved());
    try std.testing.expectEqual(@as(f32, 0), menu.glow[1].sample.distance);

    // Movement inside the same row still repaints.
    menu.pointer = .{ 60, 30 };
    try std.testing.expect(menu.glowMoved());

    // Beyond the menu every position is the same inactive sample.
    menu.pointer = .{ 300, 300 };
    try std.testing.expect(menu.glowMoved());
    try std.testing.expect(std.math.isInf(menu.glow[1].sample.distance));
    try std.testing.expect(!menu.glowMoved());
    menu.pointer = .{ 400, 350 };
    try std.testing.expect(!menu.glowMoved());

    // Close resets the whole menu: a reopen starts without stale proximity.
    menu.close();
    try std.testing.expect(menu.pointer == null);
    try std.testing.expectEqual(@as(usize, 0), menu.glow_count);
    try std.testing.expect(std.math.isInf(menu.glow[1].sample.distance));
}
