//! The window grid (docs/plans/border-window-controls.md §6): Super+click on
//! a window opens a 3 × 3 grid with its center under the pointer. The eight
//! outer cells are the control band's commands (tile, maximize, minimize,
//! or Restore when the window is already there); the center opens a second
//! grid of window actions (Close at 9, where a close button sits, and Undo
//! at 3), whose center leads back. No action sits in a center, so no click
//! lands on one by accident. Right-click dismisses either page.
//! The cell under the pointer shows where the window
//! would land; leaving the grid through a cell runs it (`window_grid_flick`),
//! so a diagonal stroke that grazes a side cell still ends in the corner. A
//! click picks a cell. Main-row digits and the keypad pick the same numbered
//! cell. Input owns one grid.
const std = @import("std");
const i18n = @import("i18n");
const wlr = @import("wlroots");
const ui = @import("ui");
const sn = @import("node.zig");
const Server = @import("Server.zig");
const Toplevel = @import("Toplevel.zig");
const Output = @import("Output.zig");
const PanelBuffer = @import("panel_buffer.zig").PanelBuffer;
const popup_style = @import("popup_style.zig");
const glass = @import("glass.zig");
const material_scene = @import("effects/material_scene.zig");
const interaction_surface = ui.interaction_surface;
const button_widget = ui.widgets.button;
const window_commands = @import("window_commands.zig");
const snap = @import("snap.zig");
const Slot = ui.window_chrome.Slot;
const model = @import("desktop_model").window_grid;
const grid_model = model.Grid(Slot);
const Action = model.Action;

pub const Level = enum {
    /// Tiles, maximize, minimize.
    layout,
    /// Always on top, fullscreen, close, workspaces, floating, undo.
    actions,
};

const padding = model.padding;
const gap = model.gap;
const header = model.header;

pub const Grid = struct {
    server: ?*Server = null,
    output: ?*Output = null,
    target: ?*Toplevel = null,
    node: ?*sn.Buffer = null,
    glass_effect: ?*glass.Effect = null,
    /// The popup surface material (frosted or projected), as the window menu.
    material: material_scene.Material = .{},
    /// Pointer in grid-local logical coordinates, for the cells' edge glow;
    /// null until the pointer moves.
    pointer: ?[2]f32 = null,
    /// Each cell's glow surface from the last paint, in reading order.
    glow: [9]interaction_surface.GlowEntry = @splat(.{}),
    /// Layout coordinates.
    box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    cell: i32 = 64,
    hover: ?Slot = null,
    hover_paint: popup_style.HoverPaint = .{},
    level: Level = .layout,
    /// The pointer has been inside the center since this grid showed (a
    /// flick must start there).
    armed: bool = false,
    /// The pointer's last position, layout coordinates: a flick runs the cell
    /// its path leaves through.
    last_x: f64 = 0,
    last_y: f64 = 0,

    /// Opens over `target` with the center cell at (`x`, `y`), or as near as
    /// the output's usable area allows.
    pub fn open(self: *Grid, server: *Server, target: *Toplevel, x: f64, y: f64) void {
        self.close();
        const output = Output.atLayout(server, x, y) orelse return;
        const cell: i32 = @intFromFloat(@round(std.math.clamp(ui.theme.global.window_grid_cell, 40, 120)));
        const opened = grid_model.Frame.at(x, y, cell, output.usableBox().toModel());
        self.* = .{
            .server = server,
            .output = output,
            .target = target,
            .cell = cell,
            .last_x = x,
            .last_y = y,
            .box = .fromModel(opened.box),
        };
        self.node = server.overlay_tree.createSceneBuffer(null) catch {
            self.* = .{};
            return;
        };
        self.armed = opened.inCenter(x, y);
        self.hover = opened.slotAt(x, y);
        const input = &server.input;
        input.seat.pointerClearFocus();
        input.setDefaultCursor();
        input.pointer_constraints.sync();
        self.paint();
    }

    pub fn close(self: *Grid) void {
        self.material.release();
        glass.Effect.detach(self.glass_effect);
        if (self.node) |node| node.node.destroy();
        const server = self.server;
        self.* = .{};
        if (server) |owner| {
            owner.input.move_snap.preview.hide();
            owner.input.pointer_constraints.sync();
        }
    }

    pub fn isOpen(self: *const Grid) bool {
        return self.node != null;
    }

    /// The window under the grid is going away.
    pub fn forget(self: *Grid, toplevel: *Toplevel) void {
        if (self.target == toplevel) self.close();
    }

    fn frame(self: *const Grid) grid_model.Frame {
        return .{ .box = self.box.toModel(), .cell = self.cell };
    }

    pub fn motion(self: *Grid, x: f64, y: f64) void {
        const cells = self.frame();
        const from_x = self.last_x;
        const from_y = self.last_y;
        self.last_x = x;
        self.last_y = y;
        if (cells.inCenter(x, y)) self.armed = true;
        const flick = self.server.?.config.compositor.window_grid_flick;
        if (flick and self.armed) {
            if (cells.leavesBy(from_x, from_y, x, y)) |slot| {
                self.choose(slot);
                return;
            }
        }
        self.pointer = .{
            @floatCast(x - @as(f64, @floatFromInt(self.box.x))),
            @floatCast(y - @as(f64, @floatFromInt(self.box.y))),
        };
        const next = cells.slotAt(x, y);
        // Flicks and Enter need the latest cell immediately. Once a frame
        // is pending, paint will sample the latest pointer for all nine cells.
        const changed = next != self.hover;
        self.hover = next;
        if (self.hover_paint.pending) return;
        if (!changed and !interaction_surface.resampleGlow(&self.glow, self.pointer)) return;
        if (self.output) |output| self.hover_paint.request(output);
    }

    pub fn paintHover(self: *Grid, output: *Output) void {
        if (self.output == output and self.hover_paint.pending) self.paint();
    }

    pub fn press(self: *Grid, x: f64, y: f64, button: u32) void {
        if (button == btn_right) return self.close();
        const cells = self.frame();
        const slot = cells.slotAt(x, y) orelse {
            if (!cells.box.containsPoint(x, y)) self.close();
            return;
        };
        if (button != btn_left) return;
        self.choose(slot);
    }

    pub fn key(self: *Grid, sym: u32) void {
        if (grid_model.slotForKey(sym)) |slot| return self.choose(slot);
        switch (sym) {
            0xff1b => self.close(), // Escape
            0xff0d, 0xff8d, 0x20 => if (self.hover) |slot| self.choose(slot), // Return, keypad Enter, Space
            0xff51, 0xff52, 0xff53, 0xff54 => { // Left, Up, Right, Down
                self.hover = grid_model.step(self.hover orelse .center, sym);
                self.paint();
            },
            else => {},
        }
    }

    fn choose(self: *Grid, slot: Slot) void {
        const server = self.server orelse return;
        const target = self.target orelse return self.close();
        if (slot == .center) {
            // Between the two grids. Flicking starts again once the pointer
            // has been back in the center.
            self.level = if (self.level == .layout) .actions else .layout;
            self.armed = false;
            self.hover = .center;
            self.paint();
            return;
        }
        const level = self.level;
        self.close();
        if (!target.in_world) return;
        switch (level) {
            .layout => if (window_commands.forSlot(target, slot)) |command| window_commands.run(server, target, command),
            .actions => if (action(server, target, slot)) |chosen| runAction(server, target, chosen),
        }
    }

    fn paint(self: *Grid) void {
        self.hover_paint.pending = false;
        const output = self.output orelse return;
        const node = self.node orelse return;
        const target = self.target orelse return;
        const server = self.server orelse return;
        const scale = output.wlr_output.scale;
        const buf = PanelBuffer.create(self.box.width, self.box.height, scale) catch return;
        defer buf.base.drop();
        var renderer = ui.paint.Renderer.init(buf.pixels, buf.width, buf.height, scale);
        const palette = ui.theme.global;
        renderer.palette = palette;
        const width: f32 = @floatFromInt(self.box.width);
        const surface: popup_style.Surface = if (material_scene.frosted(server)) |look|
            .{ .material = true, .blur = look.blur }
        else
            .{ .projected = true, .alpha = 1 };
        popup_style.background(&renderer, buf, width, @floatFromInt(self.box.height), 0, 0, false, surface);
        renderer.drawText(padding + 4, 4, width - 2 * padding - 8, header - 4, .{ .content = target.title(), .font_size = palette.title_size, .weight = 600, .color = palette.window_fg });
        const cell: f32 = @floatFromInt(self.cell);
        for (grid_model.slots, 0..) |slot, index| {
            const column: f32 = @floatFromInt(index % 3);
            const row: f32 = @floatFromInt(index / 3);
            const x = padding + column * (cell + gap);
            const y = header + padding + row * (cell + gap);
            const face = self.faceOf(server, target, slot);
            const hovered = self.hover == slot;
            // The theme's button: its relief (raised at rest on relief
            // themes), pressed relief and accent when hovered, edge glow.
            const entry = &self.glow[index];
            entry.* = .{ .rect = .{ .x = x, .y = y, .w = cell, .h = cell }, .radius = palette.radius_md, .enabled = face.enabled };
            const sample = interaction_surface.glowEntrySample(entry, self.pointer);
            button_widget.paintBackground(&renderer, .{ .x = x, .y = y, .w = cell, .h = cell }, .{
                .radius = palette.radius_md,
                .destructive = face.danger,
            }, .{
                .pointer = if (!face.enabled) .disabled else if (hovered) .hover else .idle,
                // Sunk in and accent-tinted, as the band's hovered segment.
                .selected = hovered and face.enabled,
                .proximity_distance = sample.distance,
                .proximity_x = sample.x,
                .proximity_y = sample.y,
            });
            const ink = if (!face.enabled) withAlpha(palette.window_fg, 0.35) else if (face.danger) palette.danger else palette.window_fg;
            const digit = grid_model.digits[index .. index + 1];
            renderer.drawText(x + 5, y + 2, 12, 14, .{ .content = digit, .font_size = palette.font_size * 0.8, .color = withAlpha(palette.window_fg, 0.45) });
            switch (face.glyph) {
                .swap => drawSwap(&renderer, x + cell / 2, y + cell * 0.42, ink),
                .screen => |part| drawScreen(&renderer, part, x + cell / 2, y + cell * 0.42, ink),
                .icon => |id| renderer.drawIcon(x + cell / 2 - 9, y + cell * 0.42 - 9, 18, 18, .{ .id = id, .color = ink }),
            }
            renderer.drawTextCentered(x + 2, y + cell * 0.66, cell - 4, cell * 0.3, .{ .content = face.label, .font_size = palette.font_size * 0.9, .color = ink });
        }
        node.setBuffer(&buf.base);
        node.setDestSize(self.box.width, self.box.height);
        node.setFilterMode(.bilinear);
        node.node.setPosition(self.box.x, self.box.y);
        // The landing preview raises itself: the grid goes above it.
        self.showLanding(server, target);
        node.node.raiseToTop();
        popup_style.configureGlass(&self.glass_effect, server.glass_engine, node, 1, surface);
        const tokens = ui.theme.global;
        self.material.sync(output, node, .{
            .forced_frosted = true,
            .final = self.box,
            .radius = tokens.popup_radius,
            .fill = tokens.popup_bg orelse tokens.window_bg,
        });
    }

    /// Where the hovered cell would put the window, outlined as a drag's drop
    /// target is; Close outlines the window in the danger color.
    fn showLanding(self: *const Grid, server: *Server, target: *Toplevel) void {
        const preview = &server.input.move_snap.preview;
        const slot = self.hover orelse return preview.hide();
        const shown: ?struct { box: wlr.Box, tone: snap.Preview.Tone } = switch (self.level) {
            .layout => if (window_commands.forSlot(target, slot)) |command|
                if (window_commands.landing(server, target, command)) |box| .{ .box = box, .tone = .accent } else null
            else
                null,
            .actions => if (action(server, target, slot)) |chosen| switch (chosen) {
                .close => .{ .box = window_commands.currentBox(target), .tone = .danger },
                .fullscreen => if (target.fullscreen) null else if (window_commands.fullscreenBox(server, target)) |box| .{ .box = box, .tone = .accent } else null,
                .float_toggle => if (window_commands.toggleFloatingLanding(server, target)) |box| .{ .box = box, .tone = .accent } else null,
                .always_on_top, .workspace_prev, .workspace_next, .always_float_app, .undo => null,
            } else null,
        };
        if (shown) |landing| preview.showTone(server.overlay_tree, landing.box, landing.tone) else preview.hide();
    }

    fn faceOf(self: *const Grid, server: *Server, target: *Toplevel, slot: Slot) Face {
        if (slot == .center) return switch (self.level) {
            .layout => .{ .label = i18n.tr("More"), .glyph = .{ .icon = .more } },
            .actions => .{ .label = i18n.tr("Back"), .glyph = .{ .icon = .grid } },
        };
        return switch (self.level) {
            .layout => layoutFace(slot, window_commands.forSlot(target, slot)),
            .actions => actionFace(server, target, slot),
        };
    }
};

/// What a cell shows.
const Face = struct {
    label: []const u8,
    glyph: union(enum) {
        swap,
        /// A small screen with this part (x, y, w, h as fractions) filled.
        screen: [4]f32,
        icon: ui.layout.IconId,
    },
    enabled: bool = true,
    danger: bool = false,
};

/// The action at `slot` if it can do something for `target` now.
fn action(server: *Server, target: *Toplevel, slot: Slot) ?Action {
    const chosen = grid_model.actionAt(slot) orelse return null;
    const usable = switch (chosen) {
        .always_on_top, .fullscreen, .close, .undo => true,
        .workspace_prev => neighborWorkspace(server, target, false) != null,
        .workspace_next => neighborWorkspace(server, target, true) != null,
        .float_toggle => window_commands.canToggleFloating(server, target),
        .always_float_app => server.world.workspaces.active and target.appId().len > 0 and !server.greeter_mode,
    };
    return if (usable) chosen else null;
}

fn runAction(server: *Server, target: *Toplevel, chosen: Action) void {
    switch (chosen) {
        .always_on_top => @import("window_stacking.zig").toggle(target),
        .fullscreen => target.toggleFullscreen(),
        .close => target.closeWindow(),
        .workspace_prev, .workspace_next => if (neighborWorkspace(server, target, chosen == .workspace_next)) |id| server.world.workspaces.moveTo(target, id),
        .float_toggle => window_commands.toggleFloating(server, target),
        .always_float_app => {
            const tiling = @import("auto_tiling.zig");
            tiling.execute(server, target, if (tiling.savedChoice(target) orelse false) .always_tile_app else .always_float_app);
        },
        .undo => @import("config_runtime/actions.zig").undoLast(server),
    }
}

fn neighborWorkspace(server: *Server, target: *Toplevel, forward: bool) ?u8 {
    const spaces = &server.world.workspaces;
    return if (spaces.active) model.neighborWorkspace(&spaces.slots, @import("workspaces.zig").count, target.workspace_id, forward) else null;
}

fn actionFace(server: *Server, target: *Toplevel, slot: Slot) Face {
    const chosen = grid_model.actionAt(slot).?;
    const enabled = action(server, target, slot) != null;
    return switch (chosen) {
        .always_on_top => .{ .label = if (@import("window_stacking.zig").alwaysOnTop(target)) i18n.tr("Not on top") else i18n.tr("On top"), .glyph = .{ .icon = .layers }, .enabled = enabled },
        .fullscreen => .{ .label = if (target.fullscreen) i18n.tr("Leave full") else i18n.tr("Fullscreen"), .glyph = .{ .icon = .maximize }, .enabled = enabled },
        .close => .{ .label = i18n.tr("Close"), .glyph = .{ .icon = .close }, .enabled = enabled, .danger = true },
        .workspace_prev => .{ .label = i18n.tr("Workspace"), .glyph = .{ .icon = .chevron_left }, .enabled = enabled },
        .workspace_next => .{ .label = i18n.tr("Workspace"), .glyph = .{ .icon = .chevron_right }, .enabled = enabled },
        .float_toggle => .{ .label = if (target.layout() == .floating) i18n.tr("Tile") else i18n.tr("Float"), .glyph = .{ .icon = .desktop_tiles }, .enabled = enabled },
        .always_float_app => .{ .label = if (@import("auto_tiling.zig").savedChoice(target) orelse false) i18n.tr("Always tile") else i18n.tr("Always float"), .glyph = .{ .icon = .pin }, .enabled = enabled },
        .undo => .{ .label = i18n.tr("Undo"), .glyph = .{ .icon = .undo }, .enabled = enabled },
    };
}

fn layoutFace(slot: Slot, command: ?window_commands.Command) Face {
    if (command) |chosen| if (chosen == .swap and chosen.swap.join_tile == null) return .{
        .label = if (chosen.swap.side == .before) i18n.tr("Swap Left") else i18n.tr("Swap Right"),
        .glyph = .swap,
    };
    const restore = if (command) |chosen| chosen == .restore or chosen == .restore_strip_column or (chosen == .layout and chosen.layout == .floating) else false;
    const part: [4]f32 = if (restore) .{ 0.3, 0.3, 0.4, 0.4 } else switch (slot) {
        .top => .{ 0, 0, 1, 1 },
        .bottom => .{ 0.15, 0.78, 0.7, 0.22 },
        .left => .{ 0, 0, 0.5, 1 },
        .right => .{ 0.5, 0, 0.5, 1 },
        .top_left => .{ 0, 0, 0.5, 0.5 },
        .top_right => .{ 0.5, 0, 0.5, 0.5 },
        .bottom_left => .{ 0, 0.5, 0.5, 0.5 },
        .bottom_right => .{ 0.5, 0.5, 0.5, 0.5 },
        .center => unreachable,
    };
    const label: []const u8 = if (command == null) "" else if (restore) i18n.tr("Restore") else switch (slot) {
        .bottom => i18n.tr("Minimize"),
        .top => i18n.tr("Maximize"),
        .left, .right => i18n.tr("Half"),
        else => i18n.tr("Quarter"),
    };
    return .{ .label = label, .glyph = .{ .screen = part }, .enabled = command != null };
}

/// Two opposed arrows, using the same theme ink as the other cell icons.
fn drawSwap(renderer: *ui.paint.Renderer, x: f32, y: f32, ink: [4]f32) void {
    renderer.fillRect(x - 9, y - 4, 16, 1.5, .{ .color = ink });
    renderer.drawIcon(x + 3, y - 9, 11, 11, .{ .id = .chevron_right, .color = ink });
    renderer.fillRect(x - 7, y + 3, 16, 1.5, .{ .color = ink });
    renderer.drawIcon(x - 14, y - 2, 11, 11, .{ .id = .chevron_left, .color = ink });
}

/// A small screen with `part` of it filled in.
fn drawScreen(renderer: *ui.paint.Renderer, part: [4]f32, cx: f32, cy: f32, ink: [4]f32) void {
    const w: f32 = 26;
    const h: f32 = 18;
    const x = cx - w / 2;
    const y = cy - h / 2;
    const line = withAlpha(ink, 0.8);
    renderer.fillRect(x, y, w, 1.5, .{ .color = line });
    renderer.fillRect(x, y + h - 1.5, w, 1.5, .{ .color = line });
    renderer.fillRect(x, y, 1.5, h, .{ .color = line });
    renderer.fillRect(x + w - 1.5, y, 1.5, h, .{ .color = line });
    const inset: f32 = 3;
    renderer.fillRect(x + inset + part[0] * (w - 2 * inset), y + inset + part[1] * (h - 2 * inset), part[2] * (w - 2 * inset), part[3] * (h - 2 * inset), .{ .color = withAlpha(ink, 0.55), .radius = 1 });
}

const btn_left = 0x110;
const btn_right = 0x111;

fn withAlpha(rgba: [4]f32, alpha: f32) [4]f32 {
    return .{ rgba[0], rgba[1], rgba[2], rgba[3] * alpha };
}

test "right-click dismisses either grid without choosing the cell" {
    for ([_]Level{ .layout, .actions }) |level| {
        var grid: Grid = .{ .level = level, .hover = .top_right, .armed = true };
        grid.press(100, 100, btn_right);
        try std.testing.expectEqual(Level.layout, grid.level);
        try std.testing.expectEqual(@as(?Slot, null), grid.hover);
        try std.testing.expect(!grid.armed);
    }
}
