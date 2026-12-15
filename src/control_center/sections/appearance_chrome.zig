//! Appearance callbacks for fonts, chrome, motion, taskbar position and cursor.

const std = @import("std");
const i18n = @import("i18n");
const theme = @import("ui").theme;
const main = @import("../../main.zig");
const setting_save = @import("config").setting_save;
const settings_portal = @import("../../session/settings_portal.zig");
const loader = @import("config").loader;
const cursor_theme = @import("../../cursor_theme.zig");
const anim = @import("ui").anim;
const ipc_animations = @import("../../ipc/animations.zig");
const applyThemeChange = @import("appearance_themes.zig").applyThemeChange;
const applyThemeChangeImpl = @import("appearance_themes.zig").applyThemeChangeImpl;
const section = @import("appearance_dock.zig").section;
const font_values = @import("appearance.zig").font_values;
const shadow_size_values = @import("appearance.zig").shadow_size_values;
const shadow_alpha_values = @import("appearance.zig").shadow_alpha_values;
const anim_speed_values = @import("appearance.zig").anim_speed_values;
const reduced_motion_values = @import("appearance.zig").reduced_motion_values;
const focus_zoom_labels = @import("appearance.zig").focus_zoom_labels;
const focus_zoom_descriptions = @import("appearance.zig").focus_zoom_descriptions;
const px_window_gap = @import("appearance.zig").px_window_gap;

/// A flame-effect toggle. Live first (reconfiguring drops any running effect),
/// then saved; the other two effects keep their state (`Config.setEnabled`).
pub fn EffectToggle(comptime kind: @import("config").effects.Target) type {
    return struct {
        pub fn changed(owner: ?*anyopaque, _: usize, on: bool) void {
            const server = section(owner).cc.server;
            const effects = &server.config.effects;
            const now = switch (kind) {
                .window_move => effects.window_move,
                .window_minimize => effects.minimize(),
                .window_resize => effects.resize(),
            };
            if (now.enabled == on) return;
            const pinned = effects.setEnabled(kind, on);
            @import("../../effects/window_move.zig").configure(server);
            setting_save.saveEffect(main.gpa, server.io, server.config.path, effects.*, kind, pinned) catch |err| {
                std.log.warn("could not save {s} effect: {}", .{ @tagName(kind), err });
            };
        }
    };
}

pub fn ClockStyle(comptime key: []const u8) type {
    return struct {
        pub fn changed(owner: ?*anyopaque, _: usize, on: bool) void {
            const self = section(owner);
            const server = self.cc.server;
            if (theme.taskbar_override) |*chosen| {
                @field(chosen, key) = on;
                if (server.config.path.len > 0) loader.replaceTaskbarThemeSection(main.gpa, server.io, server.config.path, chosen.*);
                server.refreshTaskbarsGeometry();
                if (server.input.open_control_center) |cc| cc.refresh();
            } else {
                @field(theme.global, key) = on;
                applyThemeChangeImpl(self, true);
            }
        }
    };
}

pub fn onFontFamilyChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const self = section(owner);
    const families = self.font_families orelse return;
    if (index >= families.len or std.mem.eql(u8, theme.global.font, families[index])) return;
    // Theme strings outlive the panel, matching theme.parse's ownership.
    theme.global.font = self.cc.server.config.arena.allocator().dupe(u8, families[index]) catch return;
    applyThemeChangeImpl(section(owner), true);
    {
        const server = section(owner).cc.server;
        if (server.input.open_control_center) |cc| cc.refresh();
    }
}

pub fn onFontRenderingChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const mode = std.enums.fromInt(theme.FontRendering, index) orelse return;
    if (theme.global.font_rendering == mode) return;
    theme.global.font_rendering = mode;
    applyThemeChangeImpl(section(owner), true);
}

pub fn onFontSizeChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const delta = font_values[index] - theme.global.font_size;
    theme.global.button_font_size = @max(1, theme.global.button_font_size + delta);
    theme.global.title_size = @max(1, theme.global.title_size + delta);
    theme.global.taskbar_title_size = @max(1, theme.global.taskbar_title_size + delta);
    theme.global.font_size = font_values[index];
    applyThemeChange(section(owner));
}

pub fn ChromeSetting(comptime key: []const u8) type {
    return struct {
        pub fn changed(owner: ?*anyopaque, _: usize, index: usize) void {
            const self = section(owner);
            const server = self.cc.server;
            const previous = @field(server.config.compositor, key);
            const mode = std.enums.fromInt(@TypeOf(previous), index) orelse return;
            if (mode == previous) return;
            setting_save.saveCompositor(main.gpa, server.io, server.config.path, key, mode) catch |err| {
                std.log.warn("could not save " ++ key ++ ": {}", .{err});
                const control = &@field(self, key ++ "_children")[1];
                control.kind.segmented.selected = @backingInt(previous);
                control.markDirty();
                return;
            };
            @field(server.config.compositor, key) = mode;
            var iterator = server.world.toplevels.iterator(.forward);
            while (iterator.next()) |top| top.refreshDecorations();
            server.scheduleFrames();
        }
    };
}

pub fn onChromePositionChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const positions = [_][]const u8{ "top", "left", "right" };
    if (index >= positions.len) return;
    theme.global.chrome_position = positions[index];
    applyThemeChange(section(owner));
}

pub fn onTabPositionChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const positions = [_][]const u8{ "follow", "top", "side" };
    if (index >= positions.len) return;
    theme.global.tab_position = positions[index];
    applyThemeChange(section(owner));
}

pub fn onStackPositionChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const positions = [_][]const u8{ "left", "right" };
    if (index >= positions.len) return;
    theme.global.stack_position = positions[index];
    applyThemeChange(section(owner));
}

pub fn onRadiusChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    theme.applyRadiusPreset(&theme.global, @fromBackingInt(@intCast(index)));
    applyThemeChange(section(owner));
}

pub fn onShadowChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    theme.global.shadow_size = shadow_size_values[index];
    theme.global.shadow[3] = shadow_alpha_values[index];
    applyThemeChange(section(owner));
}

pub fn onBorderGlowChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    if (theme.global.border_glow_enabled == on) return;
    theme.global.border_glow_enabled = on;
    applyThemeChange(section(owner));
}

pub fn onButtonHoverGlowChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    if (theme.global.button_hover_glow_enabled == on) return;
    theme.global.button_hover_glow_enabled = on;
    applyThemeChange(section(owner));
}

pub fn onChromeOpacityChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const self = section(owner);
    const clamped = std.math.clamp(value, 0.0, 1.0);
    theme.global.window_bg[3] = clamped;
    const formatted = std.fmt.bufPrint(&self.opacity_value_buf, "{d}%", .{@as(i32, @intFromFloat(@round(clamped * 100.0)))}) catch "?";
    self.opacity_header_children[1].kind.text.content = formatted;
    self.opacity_header_children[1].markDirty();
    applyThemeChange(section(owner));
}

pub fn onChromeDarknessChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const self = section(owner);
    const clamped = std.math.clamp(value, 0.0, 1.0);
    theme.global.window_bg = theme.withChromeDarkness(theme.global.window_bg, clamped);
    const formatted = std.fmt.bufPrint(&self.darkness_value_buf, "{d}%", .{@as(i32, @intFromFloat(@round(clamped * 100.0)))}) catch "?";
    self.darkness_header_children[1].kind.text.content = formatted;
    self.darkness_header_children[1].markDirty();
    applyThemeChange(section(owner));
}

/// Live first, then saved: the windows ease to the new dim.
pub fn onInactiveDimChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const server = section(owner).cc.server;
    if (server.config.compositor.inactive_dim == on) return;
    server.config.compositor.inactive_dim = on;
    @import("../../config_runtime/apply.zig").applyWindowOpacity(server);
    server.scheduleFrames();
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "inactive_dim", on) catch |err| {
        std.log.warn("could not save inactive_dim: {}", .{err});
    };
}

pub fn onInactiveOpacityChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const self = section(owner);
    const server = section(owner).cc.server;
    const clamped = std.math.clamp(value, 0.0, 1.0);
    server.config.compositor.inactive_opacity = clamped;
    @import("../../config_runtime/apply.zig").applyInactiveOpacity(server);
    server.scheduleFrames();
    const formatted = std.fmt.bufPrint(&self.inactive_opacity_value_buf, "{d}%", .{@as(i32, @intFromFloat(@round(clamped * 100.0)))}) catch "?";
    self.inactive_opacity_header_children[1].kind.text.content = formatted;
    self.inactive_opacity_header_children[1].markDirty();
    if (@import("../slider_live.zig").hold(self.cc, "inactive_opacity")) return;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "inactive_opacity", clamped) catch |err| {
        std.log.warn("could not save inactive_opacity: {}", .{err});
    };
}

/// Terminals read their alpha at launch, so this only reaches terminals opened
/// afterwards (`config/terminal_theme.zig`); nothing to apply live.
pub fn onTerminalOpacityChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const self = section(owner);
    const server = self.cc.server;
    const clamped = std.math.clamp(value, 0.0, 1.0);
    server.config.compositor.terminal_opacity = clamped;
    const formatted = std.fmt.bufPrint(&self.terminal_opacity_value_buf, "{d}%", .{@as(i32, @intFromFloat(@round(clamped * 100.0)))}) catch "?";
    self.terminal_opacity_header_children[1].kind.text.content = formatted;
    self.terminal_opacity_header_children[1].markDirty();
    if (@import("../slider_live.zig").hold(self.cc, "terminal_opacity")) return;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "terminal_opacity", clamped) catch |err| {
        std.log.warn("could not save terminal_opacity: {}", .{err});
    };
}

/// Slider range only; the config accepts up to 512.
pub const max_window_gap = 64;

pub fn onWindowGapChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const self = section(owner);
    const server = section(owner).cc.server;
    const gap: u32 = @intFromFloat(std.math.clamp(@round(value), 0.0, max_window_gap));
    if (gap == server.config.compositor.windowGap()) return;
    server.config.compositor.window_gap = gap;
    const formatted = std.fmt.bufPrint(&self.px[px_window_gap].value_buf, "{d}px", .{gap}) catch "?";
    self.px[px_window_gap].updateValue(formatted);
    // Snapped windows follow on release while the pointer is dragging.
    if (@import("../slider_live.zig").hold(self.cc, "window_gap")) return;
    @import("../slider_live.zig").refitTiledWindows(server);
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "window_gap", gap) catch |err| {
        std.log.warn("could not save window_gap: {}", .{err});
    };
}

pub fn onTaskbarPositionChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    if (index >= 4) return;
    const self = section(owner);
    const server = self.cc.server;
    const position: @TypeOf(server.config.compositor.taskbar_position) = @fromBackingInt(@intCast(index));
    if (position == server.config.compositor.taskbar_position) return;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "taskbar_position", position) catch |err| {
        std.log.warn("could not save taskbar position: {}", .{err});
        self.taskbar_position_children[1].kind.segmented.selected = @backingInt(server.config.compositor.taskbar_position);
        self.taskbar_position_children[1].markDirty();
        return;
    };
    server.config.compositor.taskbar_position = position;
    server.applyTaskbarPosition();
}

pub fn onTaskbarIconsChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const self = section(owner);
    const server = self.cc.server;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "taskbar_icons_only", on) catch |err| {
        std.log.warn("could not save taskbar window button style: {}", .{err});
        self.cc.refresh();
        return;
    };
    server.config.compositor.taskbar_icons_only = on;
    server.applyTaskbarPosition();
}

pub fn onTaskbarAutoHideChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const self = section(owner);
    const server = self.cc.server;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "taskbar_auto_hide", on) catch |err| {
        std.log.warn("could not save taskbar auto-hide: {}", .{err});
        self.taskbar_auto_hide_children[1].kind.toggle.on = server.config.compositor.taskbar_auto_hide;
        self.taskbar_auto_hide_children[1].markDirty();
        return;
    };
    server.config.compositor.taskbar_auto_hide = on;
    // A hidden bar keeps windows out of no strip; a parked one needs a frame to show again.
    server.applyTaskbarPosition();
    server.scheduleFrames();
}

pub fn onTaskbarAlignmentChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    if (index > 2) return;
    const self = section(owner);
    const server = self.cc.server;
    const alignment: @TypeOf(server.config.compositor.taskbar_alignment) = @fromBackingInt(@intCast(index));
    if (alignment == server.config.compositor.taskbar_alignment) return;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "taskbar_alignment", alignment) catch |err| {
        std.log.warn("could not save taskbar alignment: {}", .{err});
        self.taskbar_alignment_children[1].kind.segmented.selected = @backingInt(server.config.compositor.taskbar_alignment);
        self.taskbar_alignment_children[1].markDirty();
        return;
    };
    server.config.compositor.taskbar_alignment = alignment;
    server.refreshTaskbarsGeometry();
}

pub fn onFocusZoomChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    if (index >= focus_zoom_labels.len) return;
    const self = section(owner);
    const server = section(owner).cc.server;
    const mode: @import("../../camera.zig").FocusZoom = @fromBackingInt(@intCast(index));
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "focus_zoom", mode) catch |err| {
        std.log.warn("could not save focus_zoom: {}", .{err});
        return;
    };
    server.config.compositor.focus_zoom = mode;
    server.world.refreshFocusZoom();
    self.focus_zoom_children[2].kind.text.content = focus_zoom_descriptions[index].get();
    self.focus_zoom_children[2].markDirty();
}

pub fn onSwitcherStyleChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const self = section(owner);
    const server = self.cc.server;
    const Style = @TypeOf(server.config.compositor.switcher_style);
    if (index >= std.meta.fieldNames(Style).len) return;
    const style: Style = @fromBackingInt(@intCast(index));
    if (style == server.config.compositor.switcher_style) return;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "switcher_style", style) catch |err| {
        std.log.warn("could not save switcher style: {}", .{err});
        self.switcher_style_children[1].kind.segmented.selected = @backingInt(server.config.compositor.switcher_style);
        self.switcher_style_children[1].markDirty();
        return;
    };
    server.config.compositor.switcher_style = style;
}

/// Takes effect at once: compositor dialogs through `applyDialogButtonOrder`,
/// app clients when they see the saved file.
pub fn onDialogButtonOrderChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const self = section(owner);
    const server = self.cc.server;
    const Order = @TypeOf(server.config.compositor.dialog_button_order);
    if (index >= std.meta.fieldNames(Order).len) return;
    const order: Order = @fromBackingInt(@intCast(index));
    if (order == server.config.compositor.dialog_button_order) return;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "dialog_button_order", order) catch |err| {
        std.log.warn("could not save dialog button order: {}", .{err});
        self.dialog_button_order_children[1].kind.segmented.selected = @backingInt(server.config.compositor.dialog_button_order);
        self.dialog_button_order_children[1].markDirty();
        return;
    };
    server.config.compositor.dialog_button_order = order;
    @import("../../config_runtime/apply.zig").applyDialogButtonOrder(server);
}

/// Takes effect at once: windows refit through `applyWindowControls`.
pub fn onWindowControlsChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const self = section(owner);
    const server = self.cc.server;
    const Controls = @TypeOf(server.config.compositor.window_controls);
    if (index >= std.meta.fieldNames(Controls).len) return;
    const controls: Controls = @fromBackingInt(@intCast(index));
    if (controls == server.config.compositor.window_controls) return;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "window_controls", controls) catch |err| {
        std.log.warn("could not save window controls: {}", .{err});
        self.window_controls_children[1].kind.segmented.selected = @backingInt(server.config.compositor.window_controls);
        self.window_controls_children[1].markDirty();
        return;
    };
    server.config.compositor.window_controls = controls;
    @import("../../config_runtime/apply.zig").applyWindowControls(server);
}

/// Saved explicitly once touched; unset, the grid follows the controls style.
pub fn onWindowGridChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const server = section(owner).cc.server;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "window_grid", on) catch |err| {
        std.log.warn("could not save window_grid: {}", .{err});
        return;
    };
    server.config.compositor.window_grid = on;
}

pub fn onDragFeedbackChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const server = section(owner).cc.server;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "drag_feedback", on) catch |err| {
        std.log.warn("could not save drag_feedback: {}", .{err});
        return;
    };
    server.config.compositor.drag_feedback = on;
    server.scheduleFrames();
}

pub fn onDragScaleChanged(owner: ?*anyopaque, _: usize, value: f32) void {
    const self = section(owner);
    const server = self.cc.server;
    // The slider's f32 steps drift (1.0299999); keep the saved value to its step.
    const scale = std.math.clamp(@round(value * 1000) / 1000, loader.drag_scale_min, loader.drag_scale_max);
    server.config.compositor.drag_scale = scale;
    server.scheduleFrames();
    self.drag_scale_header_children[1].kind.text.content = std.fmt.bufPrint(&self.drag_scale_value_buf, "{d:.3}×", .{scale}) catch "?";
    self.drag_scale_header_children[1].markDirty();
    if (@import("../slider_live.zig").hold(self.cc, "drag_scale")) return;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "drag_scale", scale) catch |err| {
        std.log.warn("could not save drag_scale: {}", .{err});
    };
}

pub fn onAnimationsEnabledChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const server = section(owner).cc.server;
    if (server.config.animations.enabled == on) return;
    const old_served = anim.servedEnableAnimations(server.config.animations);
    server.config.animations.enabled = on;
    ipc_animations.reloadSettings(server, server.config.animations);
    const new_served = anim.servedEnableAnimations(server.config.animations);
    if (!std.meta.eql(old_served, new_served)) settings_portal.emitEnableAnimations(server, new_served);
    setting_save.saveAnimations(main.gpa, server.io, server.config.path, "enabled", on) catch |err| {
        std.log.warn("could not save animations enabled: {}", .{err});
    };
}

pub fn onAnimSpeedChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const server = section(owner).cc.server;
    if (index >= anim_speed_values.len) return;
    const speed = anim_speed_values[index];
    if (server.config.animations.speed == speed) return;
    server.config.animations.speed = speed;
    ipc_animations.reloadSettings(server, server.config.animations);
    setting_save.saveAnimations(main.gpa, server.io, server.config.path, "speed", speed) catch |err| {
        std.log.warn("could not save animations speed: {}", .{err});
    };
}

pub fn onReducedMotionChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const server = section(owner).cc.server;
    if (index >= reduced_motion_values.len) return;
    const motion = reduced_motion_values[index];
    if (server.config.animations.reduced_motion == motion) return;
    const old_served = anim.servedEnableAnimations(server.config.animations);
    server.config.animations.reduced_motion = motion;
    ipc_animations.reloadSettings(server, server.config.animations);
    const new_served = anim.servedEnableAnimations(server.config.animations);
    if (!std.meta.eql(old_served, new_served)) settings_portal.emitEnableAnimations(server, new_served);
    setting_save.saveAnimations(main.gpa, server.io, server.config.path, "reduced_motion", motion) catch |err| {
        std.log.warn("could not save animations reduced_motion: {}", .{err});
    };
}

/// Choose a family, or a concrete third-party theme. Preserve the current
/// appearance and handedness where the new family has that variant.
pub fn onCursorThemePicked(owner: ?*anyopaque, _: usize, index: usize) void {
    const self = section(owner);
    const options = self.cursor_options orelse return;
    const themes = self.cursor_themes orelse return;
    if (index >= options.len) return;
    const current = cursor_theme.choiceFor(self.cc.server.input.cursorThemeName(), self.cc.server.input.hyprcursorThemeName());
    const picked: cursor_theme.Choice = switch (options[index]) {
        .concrete => |choice| choice,
        .family => |family| cursor_theme.choiceForFamily(themes, family, cursor_theme.variantFor(current.id)) orelse return,
    };
    applyCursorChoice(self, picked);
}

pub fn onCursorAppearanceChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const self = section(owner);
    const themes = self.cursor_themes orelse return;
    const appearance = std.enums.fromInt(cursor_theme.Appearance, index) orelse return;
    const current = cursor_theme.choiceFor(self.cc.server.input.cursorThemeName(), self.cc.server.input.hyprcursorThemeName());
    const variant = cursor_theme.variantFor(current.id) orelse return;
    const picked = cursor_theme.choiceForVariant(themes, .{
        .family = variant.family, .appearance = appearance, .hand = variant.hand,
    }) orelse {
        self.cc.refresh();
        return;
    };
    applyCursorChoice(self, picked);
}

pub fn onCursorHandChanged(owner: ?*anyopaque, _: usize, index: usize) void {
    const self = section(owner);
    const themes = self.cursor_themes orelse return;
    const hand = std.enums.fromInt(cursor_theme.Hand, index) orelse return;
    const current = cursor_theme.choiceFor(self.cc.server.input.cursorThemeName(), self.cc.server.input.hyprcursorThemeName());
    const variant = cursor_theme.variantFor(current.id) orelse return;
    const picked = cursor_theme.choiceForVariant(themes, .{
        .family = variant.family, .appearance = variant.appearance, .hand = hand,
    }) orelse {
        self.cc.refresh();
        return;
    };
    applyCursorChoice(self, picked);
}

/// Apply before persisting. On failure the existing compositor state remains
/// live; the UI is rebuilt from the actual current choice. With a matching
/// Xcursor companion, save both names in one transaction.
fn applyCursorChoice(self: *@import("appearance.zig").Section, picked: cursor_theme.Choice) void {
    const server = self.cc.server;
    const themes = self.cursor_themes orelse return;
    const current = cursor_theme.choiceFor(server.input.cursorThemeName(), server.input.hyprcursorThemeName());
    const same = picked.format == current.format and std.mem.eql(u8, picked.id, current.id);
    if (same and !self.cursor_save_pending) return;
    const use_hyprcursor = picked.format == .hyprcursor;
    const has_companion = use_hyprcursor and cursor_theme.indexOf(themes, .{ .id = picked.id, .format = .xcursor }) != null;
    const xcursor = if (has_companion or !use_hyprcursor) picked.id else server.input.cursorThemeName();
    const hyprcursor = if (use_hyprcursor) picked.id else "";
    if (!server.input.applyCursorThemeImpl(xcursor, hyprcursor, server.config.input.cursor_size, false, true)) {
        self.cc.refresh();
        reportCursorFailure(server, picked.id);
        return;
    }
    if (use_hyprcursor and !has_companion) {
        setting_save.saveInput(main.gpa, server.io, server.config.path, "hyprcursor_theme", hyprcursor) catch |err| {
            self.cursor_save_pending = true;
            self.cc.refresh();
            reportCursorSaveFailed(server, err);
            return;
        };
    } else {
        setting_save.saveCursorThemes(main.gpa, server.io, server.config.path, xcursor, hyprcursor) catch |err| {
            self.cursor_save_pending = true;
            self.cc.refresh();
            reportCursorSaveFailed(server, err);
            return;
        };
    }
    self.cursor_save_pending = false;
    self.cc.refresh();
}

fn reportCursorFailure(server: *@import("../../Server.zig"), id: []const u8) void {
    std.log.warn("cursor theme '{s}' failed to load", .{id});
    if (server.notifications) |manager| {
        _ = manager.postNotification(i18n.tr("Appearance"), 0, "", i18n.tr("Cursor theme did not load"), id, &.{}, 1, false, true, 5000, "", null) catch {};
    }
}

/// The live selection stays, but it could not be written: tell the user it
/// is temporary and that picking it again retries the save.
fn reportCursorSaveFailed(server: *@import("../../Server.zig"), err: anyerror) void {
    std.log.warn("could not save the cursor theme selection: {}", .{err});
    if (server.notifications) |manager| {
        _ = manager.postNotification(i18n.tr("Appearance"), 0, "", i18n.tr("Cursor theme not saved"), i18n.tr("The selection is applied but could not be saved, so it is temporary. Pick it again to retry saving."), &.{}, 1, false, true, 8000, "", null) catch {};
    }
}

/// Live first, then saved: the config watcher's reload then finds nothing
/// changed and emits no second SettingChanged.
pub fn onDarkModeChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const server = section(owner).cc.server;
    if (server.config.compositor.dark_mode == on) return;
    server.config.compositor.dark_mode = on;
    settings_portal.emitColorScheme(server);
    @import("../../config_runtime/app_colors.zig").sync(server);
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "dark_mode", on) catch |err| {
        std.log.warn("could not save dark_mode: {}", .{err});
    };
}

/// Enables or disables the launch-placeholder splash. On → 100 ms delay;
/// the splash only becomes visible if the app has not mapped within that
/// window — fast apps never show it. Off → 0 (disabled). Applied live so
/// new launches immediately reflect the change; then persisted to config.toml.
pub fn onSplashStartupChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const server = section(owner).cc.server;
    const new_val: u32 = if (on) 100 else 0;
    if (server.config.compositor.placeholder_delay_ms == new_val) return;
    server.config.compositor.placeholder_delay_ms = new_val;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "placeholder_delay_ms", new_val) catch |err| {
        std.log.warn("could not save placeholder_delay_ms: {}", .{err});
    };
}

/// Live first, then saved, like the other toggles.
pub fn onDodgeFileDragsChanged(owner: ?*anyopaque, _: usize, on: bool) void {
    const server = section(owner).cc.server;
    if (server.config.compositor.dodge_file_drags == on) return;
    server.config.compositor.dodge_file_drags = on;
    setting_save.saveCompositor(main.gpa, server.io, server.config.path, "dodge_file_drags", on) catch |err| {
        std.log.warn("could not save dodge_file_drags: {}", .{err});
    };
}
