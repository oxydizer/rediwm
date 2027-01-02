// Event-loop adapter for the production desktop App. The desktop owns
// ordinary scene buffers: one beneath all client surfaces, then the panel,
// its menu and the lock prompt.
const std = @import("std");
const c = @import("native_scene");
const isWindow = @import("native_surface_role.zig").isWindow;
const windows = @import("native_shell_windows.zig");
const installed = @hasDecl(@import("root"), "Host");
const Origin = @import("native_repaint_origin.zig");
const Raster = @import("native_shell_raster.zig").Raster;
const previews = @import("native_preview.zig");
const switcher_layout = @import("switcher/linear_layout.zig");
const alloc = std.heap.c_allocator;
const Server = c.struct_server;
const Host = c.struct_desktop_host;
const View = c.struct_scene_view;
const Box = c.struct_rediwm_snap;
const Node = c.struct_rediwm_node;
const Paint = *const fn (?*anyopaque, [*c]u32) callconv(.c) bool;
const PhysicalPaint = *const fn (?*anyopaque, [*c]u32, c_int, c_int, f32) callconv(.c) bool;
/// What the shell's parts ask for while they animate.
const frame_delay = 16;
/// Longer than a frame, even on a slow machine.
const frame_timeout = 100;
const xwayland = @hasDecl(c, "xwm_init");

comptime {
    _ = windows;
}

const move_supported = installed and @hasDecl(c, "vulkan_start");
const Shell = struct {
    perimeter: if (move_supported) @import("native_move_glow.zig").Live else void = if (move_supported) .{} else {},
    server: *Server,
    host: *const Host,
    view: View = .{},
    panel: View = .{},
    menu: View = .{},
    menu_tip: View = .{},
    /// The captions and buttons of Start's cards, above their pictures.
    start_overlay: View = .{ .passive = true },
    start_overlay_painted: bool = false,
    switcher: View = .{},
    switcher_hub: View = .{},
    switcher_visible: bool = false,
    /// Cover Flow: the row in place of the panel, and the selected window's
    /// icon and names.
    switcher_row: View = .{},
    switcher_label: View = .{},
    switcher_card: previews.RetainedCard = .{},
    row_visible: bool = false,
    label_id: u64 = 0,
    switcher_previews: previews.Deck = .{},
    start_previews: previews.Deck = .{},
    chip_preview: View = .{},
    chip_preview_raster: ?Raster = null,
    chip_preview_visible: bool = false,
    chip_previews: previews.Deck = .{},
    preview_requests: [128]previews.Request = @splat(.{}),
    preview_count: usize = 0,
    osd: View = .{},
    osd_visible: bool = false,
    tooltip: View = .{},
    tooltip_visible: bool = false,
    scrim: View = .{},
    scrim_color: u32 = 0,
    prompt: View = .{},
    prompt_box: Box = .{},
    prompt_dirty: bool = false,
    foreign_revision: u64 = 0,
    panel_visible: bool = false,
    smoke: c.struct_workspace_smoke = .{},
    drift: @import("native_workspace_drift.zig") = .{},
    smoke_retired: bool = false,
    menu_retired: bool = false,
    menu_tip_visible: bool = false,
    panel_raster: ?Raster = null,
    menu_raster: ?Raster = null,
    /// Where the menu's slide was last.
    menu_at: struct { x: c_int = 0, y: c_int = 0, fade: f32 = 0, retained: bool = false } = .{},
    /// An animation changed the picture and continues when the display shows
    /// it (`desktop_animation_presented`).
    frame_awaited: bool = false,
    /// Frames are being shown. Without them animations run on the timer.
    frames_shown: bool = true,
    wake: ?*c.struct_wl_event_source = null,
    timer: ?*c.struct_wl_event_source = null,
    idle: ?*c.struct_wl_event_source = null,
    dispatch_active: bool = false,
    repaint_detail: u32 = 0,
    followup_pending: bool = false,
    inside: bool = false,
    x: f64 = 0,
    y: f64 = 0,

    fn addView(self: *Shell, view: *View) bool {
        view.buffer = c.rediwm_buffer_create_bound(&self.server.scene.*.tree, null, null);
        if (view.buffer == null) return false;
        view.buffer.*.node.data = view;
        return true;
    }

    fn create(self: *Shell) bool {
        const server = self.server;
        const host = self.host;
        if (!self.addView(&self.view)) return false;
        c.rediwm_node_lower_to_bottom(nodeOf(&self.view));
        if (!self.addView(&self.panel) or !self.addView(&self.menu)) return false;
        if (host.menu_overlay_paint != null and !self.addView(&self.start_overlay)) return false;
        if (host.menu_tip_paint != null and !self.addView(&self.menu_tip)) return false;
        if (host.chip_preview_step != null and host.chip_preview_paint != null and host.chip_preview_card != null and !self.addView(&self.chip_preview)) return false;
        if (host.osd_step != null and host.osd_paint != null and self.addView(&self.osd)) server.osd_view = &self.osd;
        if (host.tooltip_step != null and host.tooltip_paint != null and host.tooltip_visible != null and self.addView(&self.tooltip)) server.tooltip_view = &self.tooltip;
        const loop = c.wl_display_get_event_loop(server.display);
        const fd = host.start.?(host.context, loop, server);
        if (fd < 0) return false;
        server.desktop_input = host;
        if (!c.security_init(server) or !c.foreign_init(server) or !c.foreign_manager_init(server) or !c.workspace_manager_init(server) or !c.lock_init(server) or !c.capture_init(server)) return false;
        if (xwayland) {
            if ((host.xwayland_fd >= 0 or host.start_x11 != null) and !c.xwm_init(server)) return false;
        }
        if (host.switcher_flow != null and host.switcher_label != null) server.switcher_row = presentRow;
        self.timer = c.wl_event_loop_add_timer(loop, deadline, self);
        self.wake = c.wl_event_loop_add_fd(loop, fd, c.WL_EVENT_READABLE, workerReady, self);
        return self.wake != null and self.timer != null;
    }

    // Steps the App and repaints what changed. Returns whether anything did.
    fn update(self: *Shell, wake: bool) error{Failed}!bool {
        const server = self.server;
        const host = self.host;
        if (self.foreign_revision != server.windows_revision) {
            c.foreign_sync(server);
            self.foreign_revision = server.windows_revision;
        }
        // Window modes and displays are no part of that revision.
        if (server.docks) |docks| docks.*.sync.?(server);
        var panel: c.struct_panel_box = .{ .repaint_probe = server.causal_origin != null, .backdrops = @import("native_backdrop.zig").backdrop_supported(server) };
        // Fullscreen already removes the panel from the scene in order().
        panel.panel_material = panel.backdrops and
            server.locker == null and server.guard_view == null and !server.capture_suspended;
        panel.workspace_smoke = @hasDecl(c, "vulkan_start") and panel.panel_material and server.head_count != 0 and
            server.heads[0].hdr_white == 0 and server.desktop_capture_pending == null and server.captures.next == &server.captures;
        panel.single_head_smoke = panel.workspace_smoke and server.head_count == 1 and
            !self.switcher_visible and !self.capturePickerOpen() and server.move_perimeter == null and
            server.heads[0].mode.transform == 0;
        var panel_delay: c_int = 0;
        const primary = server.heads[0].box;
        const bar_dirty = host.panel_step.?(host.context, primary.width, primary.height, server.windows_revision, &panel, &panel_delay);
        const area = within(primary, panel.work_x, panel.work_y, panel.work_width, panel.work_height);
        if (!std.meta.eql(server.work_area, area)) {
            server.work_area = area;
            c.layer_arrange(server, false);
        }
        var delay: c_int = 0;
        const dirty = host.step.?(host.context, server.logical.width, server.logical.height, wake, &delay);
        if (panel_delay > 0 and (delay == 0 or delay > panel_delay)) delay = panel_delay;
        var slide_dirty = false;
        if (self.switcher_visible and server.seat != null) {
            if (server.switcher_tick) |tick| {
                slide_dirty = tick(server.seat);
                if (server.switcher_tick != null and (delay == 0 or delay > frame_delay)) delay = frame_delay;
            }
        }
        const peek_dirty = server.desktop_gone != panel.desktop_gone;
        server.desktop_gone = panel.desktop_gone;
        const chip_dirty = self.stepChipPreview(primary, &delay);
        var controls = @import("native_band.zig").stepControls(server);
        @import("native_inactive.zig").step(server, &controls);
        if (move_supported and server.move_perimeter != null) {
            controls.changed = true;
            controls.active = true;
        }
        if (controls.active and (delay == 0 or delay > frame_delay)) delay = frame_delay;
        var osd_dirty = false;
        if (self.osd.buffer != null) {
            var osd: c.struct_osd_box = .{};
            var osd_delay: c_int = 0;
            var head: u32 = 0;
            osd_dirty = host.osd_step.?(host.context, &osd, &head, &osd_delay);
            if (osd_delay > 0 and (delay == 0 or delay > osd_delay)) delay = osd_delay;
            const area_osd = within(if (head < server.head_count) server.heads[head].box else primary, osd.x, osd.y, osd.width, osd.height);
            if (osd_dirty) {
                self.osd_visible = osd.width > 0 and osd.height > 0;
                paintView(&self.osd, area_osd, host.osd_paint.?, host.context) catch {
                    self.osd_visible = false;
                    show(nodeOf(&self.osd), false);
                };
            } else {
                c.rediwm_node_set_position(nodeOf(&self.osd), area_osd.x, area_osd.y);
            }
        }
        var tooltip_dirty = false;
        if (self.tooltip.buffer != null) {
            var tip: c.struct_osd_box = .{};
            var tip_delay: c_int = 0;
            var head: u32 = 0;
            tooltip_dirty = host.tooltip_step.?(host.context, &tip, &head, &tip_delay);
            if (tip_delay > 0 and (delay == 0 or delay > tip_delay)) delay = tip_delay;
            if (head < server.head_count) {
                const tip_area = within(server.heads[head].box, tip.x, tip.y, tip.width, tip.height);
                if (tooltip_dirty) {
                    self.tooltip_visible = tip.width > 0 and tip.height > 0;
                    paintView(&self.tooltip, tip_area, host.tooltip_paint.?, host.context) catch {
                        self.tooltip_visible = false;
                        show(nodeOf(&self.tooltip), false);
                    };
                } else c.rediwm_node_set_position(nodeOf(&self.tooltip), tip_area.x, tip_area.y);
            } else self.tooltip_visible = false;
        }
        // Preserve the ordinary shell's timer-before-paint ordering. Only a
        // pending smoke layer needs to await the updated mesh and phase.
        const defer_smoke_timer = self.smoke.controls != null or panel.paint_smoke != null;
        if (!defer_smoke_timer and c.wl_event_source_timer_update(self.timer, delay) < 0) return error.Failed;

        const bar = within(primary, panel.x, panel.y, panel.width, panel.height);
        const primary_head = &server.heads[0];
        const panel_raster: ?Raster = if (host.panel_paint_physical != null and
            primary.width > 0 and primary.height > 0 and primary_head.pixels.width > 0 and primary_head.pixels.height > 0)
            Raster.forPanel(bar, c.output_pixels(primary_head, bar))
        else
            null;
        const panel_dirty = bar_dirty or !std.meta.eql(self.panel_raster, panel_raster);
        const menu_head = self.menuHead();
        const menu = within(menu_head.box, panel.menu_x, panel.menu_y, panel.menu_width, panel.menu_height);
        const raster: ?Raster = if (panel.menu_retained) self.menu_raster else if (panel.menu_physical_raster and host.menu_paint_physical != null and
            menu_head.box.width > 0 and menu_head.box.height > 0 and menu_head.pixels.width > 0 and menu_head.pixels.height > 0)
            Raster.forMenu(menu, c.output_pixels(menu_head, menu))
        else
            null;
        const menu_dirty = !panel.menu_retained and (bar_dirty or !std.meta.eql(self.menu_raster, raster) or
            (self.smoke_retired and panel.paint_smoke != null));
        if (panel_dirty) {
            if (panel_raster) |density| {
                try paintPhysical(&self.panel, bar, density, host.panel_paint_physical.?, host.context);
            } else try paintView(&self.panel, bar, host.panel_paint.?, host.context);
            self.panel.backdrop = panel.panel_backdrop;
            self.panel_raster = panel_raster;
        } else c.rediwm_node_set_position(nodeOf(&self.panel), bar.x, bar.y);
        if (menu_dirty) {
            if (raster) |density| {
                try paintPhysical(&self.menu, menu, density, host.menu_paint_physical.?, host.context);
            } else try paintView(&self.menu, menu, host.menu_paint.?, host.context);
            if (self.start_overlay.buffer != null) self.start_overlay_painted = if (raster) |density|
                if (paintPhysical(&self.start_overlay, menu, density, host.menu_overlay_paint.?, host.context)) true else |_| false
            else
                false;
            const previous_smoke = server.workspace_smoke != null;
            const previous_tint = self.smoke.mesh.color;
            const previous_core = self.smoke.mesh.core_color;
            self.releaseControls();
            self.smoke_retired = false;
            const ink = raster orelse Raster{ .width = menu.width, .height = menu.height, .scale = 1 };
            // Transfers and Emoji trade height for width
            // within the same second-image pixel budget at 2x.
            const fits = if (raster != null)
                (menu.width <= 388 and menu.height <= 739 and ink.width <= 776 and ink.height <= 1478) or
                    (menu.width == 400 and menu.height <= 710 and ink.width <= 800 and ink.height <= 1420) or
                    (menu.width == 520 and menu.height == 550 and ink.width <= 1040 and ink.height <= 1100)
            else
                menu.width <= 368 and menu.height <= 530;
            if (panel.paint_smoke != null and panel.menu_physical_raster == (raster != null) and fits and
                menu.width == panel.menu_width and menu.height == panel.menu_height and menu.width > 0 and menu.height > 0)
            {
                if (c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, ink.width, ink.height, null, 0)) |image| {
                    if (panel.paint_smoke.?(panel.smoke_context, c.pixman_image_get_data(image), &self.smoke.mesh, ink.width, ink.height, ink.scale)) {
                        self.smoke.context = self;
                        self.smoke.notify = smokeEvent;
                        self.smoke.controls = image;
                        self.smoke.owner = &self.menu;
                        server.workspace_smoke = &self.smoke;
                    } else _ = c.pixman_image_unref(image);
                }
            }
            if (server.workspace_smoke == null) self.clearSmoke();
            // The conventional pixels can compare equal across a material
            // change. Invalidate that comparison for this menu only.
            if (previous_smoke != (server.workspace_smoke != null) or
                !std.meta.eql(previous_tint, self.smoke.mesh.color) or
                !std.meta.eql(previous_core, self.smoke.mesh.core_color)) self.menu.compared_serial = 0;
            self.menu_raster = raster;
            self.menu_retired = false;
            if (self.menu_tip.buffer != null) try self.paintMenuTip(menu_head, within(menu_head.box, panel.tip_x, panel.tip_y, panel.tip_width, panel.tip_height));
        }
        if (!panel.menu_retained) self.menu.backdrop = panel.menu_backdrop;
        const moved = self.placeMenu(&panel, menu);
        if (panel_dirty) self.panel_visible = panel.width > 0 and panel.height > 0;
        if (dirty) {
            try paintView(&self.view, server.logical, host.paint.?, host.context);
        } else c.rediwm_node_set_position(nodeOf(&self.view), server.logical.x, server.logical.y);
        if (server.causal_origin != null) {
            self.repaint_detail = panel.repaint_detail;
            if (panel_dirty or menu_dirty or chip_dirty or moved) self.repaint_detail |= Origin.detailBit(.panel);
            if (dirty) self.repaint_detail |= Origin.detailBit(.desktop);
            if (controls.changed) self.repaint_detail |= Origin.detailBit(.band_visual);
            if (osd_dirty) self.repaint_detail |= Origin.detailBit(.osd);
            if (tooltip_dirty) self.repaint_detail |= Origin.detailBit(.tooltip);
        }
        const strip_due = if (comptime installed) @import("native_auto_layout.zig").motionDue(server) else false;
        const smoke_dirty = if (comptime installed) self.stepSmoke(&panel, &delay) else false;
        if (defer_smoke_timer and c.wl_event_source_timer_update(self.timer, delay) < 0) return error.Failed;
        const changed = smoke_dirty or slide_dirty or peek_dirty or dirty or panel_dirty or menu_dirty or chip_dirty or controls.changed or moved or osd_dirty or tooltip_dirty or strip_due;
        if (panel_dirty or menu_dirty) @import("native_state_note.zig").windows(server);
        try self.paceAnimation(delay, changed);
        return changed;
    }

    /// A step that asks for the next one within a frame is an animation, and
    /// if it changed something its clock is the primary display showing the
    /// result, at whatever rate it has. Like a client's frame callback, that
    /// needs a frame even when the pixels came out the same. The timer is
    /// then only a way out when no frame comes, as with the display off.
    fn paceAnimation(self: *Shell, delay: c_int, changed: bool) error{Failed}!void {
        const server = self.server;
        const short = delay > 0 and delay <= frame_delay;
        self.frame_awaited = changed and short and !server.capture_suspended;
        // The caller repaints, and that frame carries this.
        if (self.frame_awaited) server.frame_pending |= 1;
        if (self.frame_awaited and self.frames_shown) {
            if (c.wl_event_source_timer_update(self.timer, frame_timeout) < 0) return error.Failed;
        } else if (short and server.idle_probe != null) server.idle_short_arms +|= 1;
    }

    fn releaseControls(self: *Shell) void {
        self.server.workspace_smoke = null;
        if (self.smoke.controls) |image| _ = c.pixman_image_unref(image);
        self.smoke.controls = null;
    }

    fn clearSmoke(self: *Shell) void {
        if (self.smoke.controls != null) self.smoke_retired = true;
        self.releaseControls();
        self.server.smoke_submitted = false;
        self.menu.smoke_phase = 0;
        self.drift = .{};
    }

    fn smokeEvent(context: ?*anyopaque, retire: bool) callconv(.c) void {
        const self: *Shell = @ptrCast(@alignCast(context.?));
        if (retire) return self.clearSmoke();
        if (comptime installed) {
            if (self.drift.clock.input_ms != null and self.drift.input(@import("ui").anim.nowMs()))
                desktop_changed(self.server);
        }
    }

    fn stepSmoke(self: *Shell, panel: *const c.struct_panel_box, delay: *c_int) bool {
        if (self.smoke.controls == null) return false;
        if (panel.paint_smoke == null or panel.menu_retained) {
            self.clearSmoke();
            return true;
        }
        const anim = @import("ui").anim;
        self.drift.step(anim.nowMs(), anim.outline_tick_ms, panel.smoke_speed, delay);
        // A new controls raster also needs the current phase. No change to
        // image serials or texture identity for phase-only frames.
        self.smoke.mesh.fade[1] = self.drift.phase;
        const stamp: f32 = if (panel.smoke_speed > 0) 1 + self.drift.phase else -1;
        if (self.menu.smoke_phase == stamp) return false;
        self.menu.smoke_phase = stamp;
        self.server.smoke_submitted = false;
        return true;
    }

    /// Slides and fades the menu's finished picture; its pixels are kept.
    fn placeMenu(self: *Shell, panel: *const c.struct_panel_box, menu: Box) bool {
        const at: @TypeOf(self.menu_at) = .{
            .x = panel.menu_dx,
            .y = panel.menu_dy,
            .fade = panel.menu_fade,
            .retained = panel.menu_retained,
        };
        const opacity = 1 - std.math.clamp(at.fade, 0, 1);
        c.rediwm_node_set_position(nodeOf(&self.menu), menu.x + at.x, menu.y + at.y);
        c.rediwm_buffer_set_opacity(self.menu.buffer, opacity);
        for ([_]*View{ &self.menu, &self.menu_tip, &self.scrim }) |view| view.passive = panel.menu_retained;
        if (self.menu_tip.buffer != null) {
            const primary = self.menuHead().box;
            c.rediwm_node_set_position(nodeOf(&self.menu_tip), primary.x + panel.tip_x + panel.menu_dx, primary.y + panel.tip_y + panel.menu_dy);
            c.rediwm_buffer_set_opacity(self.menu_tip.buffer, opacity);
            self.menu_tip_visible = panel.tip_width > 0 and panel.tip_height > 0;
        }
        defer self.menu_at = at;
        return !std.meta.eql(self.menu_at, at);
    }

    fn paintMenuTip(self: *Shell, head: *const c.struct_output_head, box: Box) error{Failed}!void {
        if (box.width <= 0 or box.height <= 0) return;
        const raster = Raster.forMenu(box, c.output_pixels(head, box)) orelse return;
        try paintPhysical(&self.menu_tip, box, raster, self.host.menu_tip_paint.?, self.host.context);
    }

    fn stepChipPreview(self: *Shell, primary: Box, delay: *c_int) bool {
        if (self.chip_preview.buffer == null) return false;
        var local: c.struct_osd_box = .{};
        var wait: c_int = 0;
        const changed = self.host.chip_preview_step.?(self.host.context, &local, &wait);
        if (wait > 0 and (delay.* == 0 or delay.* > wait)) delay.* = wait;
        self.chip_preview_visible = local.width > 0 and local.height > 0;
        if (!self.chip_preview_visible) return changed;
        const area = within(primary, local.x, local.y, local.width, local.height);
        const head = &self.server.heads[0];
        const raster = (if (head.pixels.width > 0 and head.pixels.height > 0) Raster.forMenu(area, c.output_pixels(head, area)) else null) orelse
            Raster{ .width = area.width, .height = area.height, .scale = 1 };
        if (!changed and std.meta.eql(self.chip_preview_raster, raster)) {
            c.rediwm_node_set_position(nodeOf(&self.chip_preview), area.x, area.y);
            return false;
        }
        paintPhysical(&self.chip_preview, area, raster, self.host.chip_preview_paint.?, self.host.context) catch {
            self.chip_preview_visible = false;
            self.chip_preview_raster = null;
            return true;
        };
        self.chip_preview_raster = raster;
        return true;
    }

    /// The window in the taskbar's preview, if it may still be shown.
    fn chipPreviewCard(self: *Shell, visible: bool) ?previews.Request {
        const server = self.server;
        if (self.chip_preview.buffer == null or !self.chip_preview_visible or !previews.allowed(server, visible) or server.head_count == 0) return null;
        // A passive notification can share the menu view. Only a live
        // menu takes input away from the chip.
        if (self.host.menu_open == null or self.host.menu_open.?(self.host.context)) return null;
        var row: c.struct_desktop_preview_card = .{};
        if (!self.host.chip_preview_card.?(self.host.context, &row) or row.id == 0 or row.width <= 0 or row.height <= 0) return null;
        return .{ .id = row.id, .box = within(server.heads[0].box, row.x, row.y, row.width, row.height) };
    }

    fn dispatch(self: *Shell, wake: bool, origin: Origin.Site) void {
        self.dispatch_active = true;
        self.followup_pending = false;
        defer self.dispatch_active = false;
        if (self.server.idle_probe != null) self.server.idle_shell_updates +|= 1;
        const changed = self.update(wake) catch return fail(self.server);
        if (changed) {
            if (self.server.idle_probe != null) self.server.idle_shell_changes +|= 1;
            @import("native_repaint_origin.zig").emitDetail(self.server, origin, self.repaint_detail);
        }
        // Repainting re-picks the pointer. A change reported by that
        // synchronous focus pass must not append another idle callback:
        // Wayland drains idle callbacks until empty, before reading input.
        // Preserve it for the next event-loop turn, ahead of animation deadlines.
        if (self.followup_pending and self.idle == null) {
            if (self.server.idle_probe != null) self.server.idle_short_arms +|= 1;
            if (c.wl_event_source_timer_update(self.timer, 1) < 0) fail(self.server);
        }
    }

    fn promptFailed(self: *Shell) void {
        self.hidePrompt();
        if (self.server.locker != null and self.server.locker.*.origin == c.LOCK_POLKIT)
            self.host.polkit_cancel.?(self.host.context);
    }

    fn hidePrompt(self: *Shell) void {
        if (self.prompt.buffer != null) c.rediwm_node_set_enabled(nodeOf(&self.prompt), false);
        self.server.guard_view = null;
    }

    // A missing prompt (including allocation failure) leaves the opaque guard
    // in place. No ordinary desktop buffer is admitted to the locked scene.
    fn orderPrompt(self: *Shell) void {
        const server = self.server;
        if (!builtinLock(server) or self.host.guard_paint == null or server.head_count == 0) return self.hidePrompt();
        if (self.prompt.buffer == null and !self.addView(&self.prompt)) return self.promptFailed();
        const area = server.heads[0].box;
        if (server.guard_view != null and !self.prompt_dirty and std.meta.eql(self.prompt_box, area)) return;
        self.prompt_box = area;
        paintView(&self.prompt, area, paintPrompt, self) catch return self.promptFailed();
        self.prompt_dirty = false;
        server.guard_view = &self.prompt;
        c.rediwm_node_set_enabled(nodeOf(&self.prompt), true);
    }

    // The panel gives way to a fullscreen window that is topmost on its output.
    fn panelCovered(self: *Shell) bool {
        const server = self.server;
        const children = &server.scene.*.tree.children;
        var link = children.prev;
        while (link != children) : (link = link.*.prev) {
            const node: *Node = @fieldParentPtr("link", @as(*c.struct_wl_list, link));
            if (node.type != c.REDIWM_NODE_TREE or !node.enabled) continue;
            const surface: *c.struct_surface = @ptrCast(@alignCast(node.data orelse return false));
            if (surface.drag_role or surface.ime_role or surface.layer != null or surface.x_unmanaged) continue;
            if (!isWindow(surface)) return false;
            const owner = c.window_owner(surface);
            const area = c.output_area(owner, true);
            const primary = server.heads[0].box;
            if (area.x != primary.x or area.y != primary.y) continue;
            return c.window_fullscreen(owner);
        }
        return false;
    }

    fn orderScrim(self: *Shell, visible: bool) void {
        const color = if (visible) if (self.host.menu_scrim) |get| get(self.host.context) else 0 else 0;
        if (color == 0 or self.server.head_count == 0) {
            if (self.scrim.buffer != null) show(nodeOf(&self.scrim), false);
            return;
        }
        if (self.scrim.buffer == null and !self.addView(&self.scrim)) return;
        if (self.scrim_color != color) {
            const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 1, 1, null, 0) orelse return;
            defer _ = c.pixman_image_unref(image);
            c.pixman_image_get_data(image)[0] = color;
            c.replace_image(&self.scrim, image);
            c.rediwm_buffer_set_source(self.scrim.buffer, .{ .width = 1, .height = 1 });
            self.scrim_color = color;
        }
        const area = self.server.heads[0].box;
        c.rediwm_node_set_position(nodeOf(&self.scrim), area.x, area.y);
        c.rediwm_buffer_set_dest_size(self.scrim.buffer, area.width, area.height);
        c.rediwm_buffer_set_opacity(self.scrim.buffer, 1 - std.math.clamp(self.menu_at.fade, 0, 1));
        show(nodeOf(&self.scrim), true);
    }

    fn capturePickerOpen(self: *const Shell) bool {
        return if (self.host.capture_picker_open) |get| get(self.host.context) else false;
    }

    fn xdgMenuHead(self: *const Shell) ?u32 {
        var head: u32 = 0;
        const get = self.host.xdg_window_menu orelse return null;
        if (get(self.host.context, &head) == 0 or head >= self.server.head_count) return null;
        return head;
    }

    fn menuHead(self: *const Shell) *const c.struct_output_head {
        const server = self.server;
        const head = if (self.capturePickerOpen()) if (self.host.capture_picker_head) |get| get(self.host.context) else 0 else self.xdgMenuHead() orelse 0;
        return &server.heads[if (head < server.head_count and server.heads[head].global != null) head else 0];
    }

    fn order(self: *Shell) void {
        self.orderPrompt();
        if (self.server.layer_count != 0) c.rediwm_node_lower_to_bottom(nodeOf(&self.view));
        const covered = self.panelCovered();
        const visible = self.panel_visible and self.server.locker == null and !covered;
        self.host.panel_visibility.?(self.host.context, visible);
        const previous_panel = nodeOf(&self.panel).enabled;
        show(nodeOf(&self.panel), visible);
        if (previous_panel != nodeOf(&self.panel).enabled) @import("native_state_note.zig").windows(self.server);
        self.orderScrim(visible);
        const menu_visible = if (self.host.menu_visible) |present| present(self.host.context) else self.host.menu_open.?(self.host.context);
        const menu_shown = !self.menu_retired and self.server.locker == null and (visible or self.capturePickerOpen() or self.xdgMenuHead() != null) and menu_visible;
        if (self.smoke.controls != null and (!menu_shown or !visible or self.server.head_count == 0 or
            self.server.guard_view != null or self.server.capture_suspended or self.server.desktop_capture_pending != null or
            self.server.heads[0].hdr_white != 0 or self.server.captures.next != &self.server.captures)) self.clearSmoke();
        const previous_menu = nodeOf(&self.menu).enabled;
        show(nodeOf(&self.menu), menu_shown);
        if (previous_menu != nodeOf(&self.menu).enabled) @import("native_state_note.zig").windows(self.server);
        const switcher_valid = if (self.switcher.buffer != null) if (self.server.switcher_valid) |check| self.server.seat != null and check(self.server.seat) else false else false;
        if (!switcher_valid or self.server.locker != null) self.switcher_visible = false;
        // Never leave two preview decks bound to the same source. Retire
        // the outgoing consumer before another can borrow its buffers.
        if (!self.switcher_visible) {
            self.switcher_previews.clear();
            self.hideRow();
        } else if (self.row_visible) if (self.server.switcher_refresh) |refresh| refresh(self.server.seat);
        const chip_card = self.chipPreviewCard(visible and !self.switcher_visible);
        if (chip_card == null) self.chip_previews.clear();
        self.syncStartPreviews(chip_card == null and menu_shown and visible and !self.switcher_visible and !self.menu_at.retained);
        if (self.start_overlay.buffer != null) {
            c.rediwm_node_set_position(nodeOf(&self.start_overlay), nodeOf(&self.menu).x, nodeOf(&self.menu).y);
            show(nodeOf(&self.start_overlay), self.start_overlay_painted and self.start_previews.active != 0);
        }
        if (self.menu_tip.buffer != null) show(nodeOf(&self.menu_tip), self.menu_tip_visible and nodeOf(&self.menu).enabled);
        if (chip_card) |request| self.chip_previews.sync(self.server, true, &.{request});
        // An empty panel shows nothing: it goes with its window.
        const chip_shown = chip_card != null and self.chip_previews.active != 0;
        if (self.chip_preview.buffer != null) {
            show(nodeOf(&self.chip_preview), chip_shown);
            if (chip_shown) c.rediwm_node_raise_to_top(&self.chip_previews.root.?.node);
        }
        if (self.server.locker != null) self.osd_visible = false;
        if (self.osd.buffer != null) show(nodeOf(&self.osd), self.osd_visible and self.server.locker == null);
        if (self.tooltip.buffer != null) show(nodeOf(&self.tooltip), self.tooltip_visible and self.server.locker == null and self.host.tooltip_visible.?(self.host.context));
        if (self.row_visible) {
            show(nodeOf(&self.switcher_row), true);
            show(nodeOf(&self.switcher_label), true);
        } else if (self.switcher.buffer != null) {
            show(nodeOf(&self.switcher), self.switcher_visible);
            if (self.switcher_visible) {
                if (self.preview_count != 0 and self.preview_requests[0].polar != null and !self.switcher_previews.syncPolar(self.server, self.preview_requests[0..self.preview_count])) {
                    const restored = if (self.server.switcher_fallback) |restore| restore(self.server.seat) else false;
                    if (!restored) desktop_switcher_hide(self.server);
                }
                if (self.switcher_visible and (self.preview_count == 0 or self.preview_requests[0].polar == null)) self.switcher_previews.sync(self.server, switcher_valid, self.preview_requests[0..self.preview_count]);
            }
            if (self.switcher_hub.buffer != null) show(nodeOf(&self.switcher_hub), self.switcher_visible and self.preview_count != 0 and self.preview_requests[0].polar != null);
        }
    }

    fn hideRow(self: *Shell) void {
        if (!self.row_visible) return;
        self.row_visible = false;
        self.label_id = 0;
        for ([_]*View{ &self.switcher_row, &self.switcher_label }) |view| {
            show(nodeOf(view), false);
            c.replace_image(view, null);
        }
        if (self.server.card_row) |render| _ = render(self.server, null, null);
    }

    // The backing menu occupies actual logical scene coordinates, including
    // its output offset. The host may supply only the exact retained raster's
    // Start image slots, relative to that menu. Recheck bounds here before
    // any source is bound by the shared Deck.
    fn syncStartPreviews(self: *Shell, visible: bool) void {
        const server = self.server;
        const read = self.host.menu_preview_cards orelse return self.start_previews.clear();
        if (!previews.allowed(server, visible) or self.menu.buffer == null or self.capturePickerOpen() or self.xdgMenuHead() != null or server.head_count == 0) return self.start_previews.clear();
        var width: c_int = 0;
        var height: c_int = 0;
        c.rediwm_buffer_size(self.menu.buffer, &width, &height);
        if (width <= 0 or height <= 0) return self.start_previews.clear();
        const node = nodeOf(&self.menu);
        const head = server.heads[0].box;
        const local_x = std.math.cast(c_int, @as(i64, node.x) - head.x) orelse return self.start_previews.clear();
        const local_y = std.math.cast(c_int, @as(i64, node.y) - head.y) orelse return self.start_previews.clear();
        if (local_x < 0 or local_y < 0 or @as(i64, local_x) + width > head.width or @as(i64, local_y) + height > head.height) return self.start_previews.clear();
        var rows: [previews.max_start_cards]c.struct_desktop_preview_card = undefined;
        const count = read(self.host.context, local_x, local_y, width, height, &rows, rows.len);
        if (count > rows.len) return self.start_previews.clear();
        var requests: [previews.max_start_cards]previews.Request = undefined;
        var used: usize = 0;
        for (rows[0..count]) |row| {
            // The card itself may reach out of the menu; what shows may not.
            const shown = row.shown;
            if (row.id == 0 or row.width <= 0 or row.height <= 0 or shown.x < 0 or shown.y < 0 or shown.width <= 0 or shown.height <= 0 or
                @as(i64, shown.x) + shown.width > width or @as(i64, shown.y) + shown.height > height) continue;
            const x = std.math.cast(i32, @as(i64, node.x) + row.x) orelse continue;
            const y = std.math.cast(i32, @as(i64, node.y) + row.y) orelse continue;
            requests[used] = .{ .id = row.id, .box = .{ .x = x, .y = y, .width = row.width, .height = row.height }, .shown = .{ .x = node.x + shown.x, .y = node.y + shown.y, .width = shown.width, .height = shown.height } };
            used += 1;
        }
        self.start_previews.sync(server, true, requests[0..used]);
    }

    fn destroy(self: *Shell) void {
        const server = self.server;
        server.move_perimeter = null;
        for ([_]?*c.struct_wl_event_source{ self.idle, self.wake, self.timer }) |source| {
            if (source) |live| _ = c.wl_event_source_remove(live);
        }
        if (server.desktop_input != null) {
            if (xwayland) {
                if (server.xwm != null) c.xwm_finish(server);
            }
            c.security_finish(server);
            if (self.host.clipboard_retire) |retire| retire(self.host.context);
            self.host.stop.?(self.host.context);
            server.desktop_input = null;
        }
        self.hideRow();
        server.switcher_row = null;
        self.clearSmoke();
        self.switcher_card.deck.deinit();
        self.switcher_previews.deinit();
        self.start_previews.deinit();
        self.chip_previews.deinit();
        server.osd_view = null;
        server.tooltip_view = null;
        for ([_]*View{ &self.prompt, &self.switcher_label, &self.switcher_row, &self.switcher_hub, &self.switcher, &self.tooltip, &self.osd, &self.chip_preview, &self.menu_tip, &self.start_overlay, &self.menu, &self.scrim, &self.panel, &self.view }) |view| {
            if (view.buffer != null) c.rediwm_node_destroy(nodeOf(view));
        }
        alloc.destroy(self);
        server.desktop = null;
    }
};

/// Inspection only: a model open flag without a live enabled menu node
/// cannot satisfy a menu wait. No presentation or repaint is requested.
pub fn panelViewVisible(server: *const Server) bool {
    const shell = of(server) orelse return false;
    if (shell.panel.buffer == null or server.locker != null) return false;
    return nodeOf(&shell.panel).enabled;
}

pub fn menuViewVisible(server: *const Server) bool {
    const shell = of(server) orelse return false;
    if (shell.menu.buffer == null or shell.menu_retired or server.locker != null) return false;
    return nodeOf(&shell.menu).enabled;
}

/// Read the applied logical bounds only for a live menu scene leaf.
pub fn menuViewBox(server: *const Server) ?Box {
    const shell = of(server) orelse return null;
    if (!menuViewVisible(server) or shell.menu.outputs == 0) return null;
    return shell.menu.box;
}

pub fn retireMove(server: *Server) void {
    server.move_perimeter = null;
    if (comptime move_supported) {
        const shell = of(server) orelse return;
        shell.perimeter.drag = null;
    }
}

pub fn sampleMove(server: *Server, damage: *Box) void {
    if (!move_supported) return;
    const shell = of(server) orelse return;
    if (shell.perimeter.drag == null and (server.seat == null or server.seat.*.grab.target == null)) return;
    shell.perimeter.update(server, damage, shell.capturePickerOpen());
}

fn of(server: *const Server) ?*Shell {
    return @ptrCast(@alignCast(server.desktop));
}

fn nodeOf(view: *View) *Node {
    return &view.buffer.*.node;
}

fn within(primary: Box, x: c_int, y: c_int, width: c_int, height: c_int) Box {
    return .{ .x = primary.x + x, .y = primary.y + y, .width = width, .height = height };
}

fn show(node: *Node, visible: bool) void {
    c.rediwm_node_set_enabled(node, visible);
    if (visible) c.rediwm_node_raise_to_top(node);
}

fn fail(server: *Server) void {
    server.failed = 1;
    c.wl_display_terminate(server.display);
}

fn builtinLock(server: *const Server) bool {
    return server.locker != null and (server.locker.*.origin == c.LOCK_BUILTIN or server.locker.*.origin == c.LOCK_POLKIT);
}

fn paintView(view: *View, box: Box, paint: Paint, context: ?*anyopaque) error{Failed}!void {
    view.physical_raster = false;
    if (box.width < 1 or box.height < 1) return c.rediwm_node_set_enabled(nodeOf(view), false);
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, box.width, box.height, null, 0) orelse return error.Failed;
    defer _ = c.pixman_image_unref(image);
    if (!paint(context, c.pixman_image_get_data(image))) return error.Failed;
    c.rediwm_node_set_position(nodeOf(view), box.x, box.y);
    c.replace_image(view, image);
    c.rediwm_buffer_set_source(view.buffer, .{ .width = @floatFromInt(box.width), .height = @floatFromInt(box.height) });
    c.rediwm_buffer_set_dest_size(view.buffer, box.width, box.height);
}

fn paintPhysical(view: *View, box: Box, raster: Raster, paint: PhysicalPaint, context: ?*anyopaque) error{Failed}!void {
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, raster.width, raster.height, null, 0) orelse return error.Failed;
    defer _ = c.pixman_image_unref(image);
    if (!paint(context, c.pixman_image_get_data(image), raster.width, raster.height, raster.scale)) return error.Failed;
    c.rediwm_node_set_position(nodeOf(view), box.x, box.y);
    c.replace_image(view, image);
    view.physical_raster = true;
    c.rediwm_buffer_set_source(view.buffer, .{ .width = @floatFromInt(raster.width), .height = @floatFromInt(raster.height) });
    c.rediwm_buffer_set_dest_size(view.buffer, box.width, box.height);
}

const SwitcherPaint = struct {
    fn hub(raw: ?*anyopaque, pixels: [*c]u32, w: c_int, h: c_int, scale: f32) callconv(.c) bool {
        const args: *SwitcherPaint = @ptrCast(@alignCast(raw.?));
        return args.host.switcher_hub.?(args.host.context, args.rows, args.count, args.box.width, pixels, w, h, scale);
    }
    host: *const Host,
    rows: [*c]const c.struct_desktop_window,
    count: usize,
    total: usize,
    selected: usize,
    box: Box,

    fn paint(data: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
        const args: *SwitcherPaint = @ptrCast(@alignCast(data.?));
        return args.host.switcher_paint.?(args.host.context, args.rows, args.count, args.total, args.selected, args.box.width, args.box.height, pixels);
    }
};

const LabelPaint = struct {
    host: *const Host,
    row: [*c]const c.struct_desktop_window,
    width: c_int,

    fn paint(raw: ?*anyopaque, pixels: [*c]u32, w: c_int, h: c_int, scale: f32) callconv(.c) bool {
        const args: *LabelPaint = @ptrCast(@alignCast(raw.?));
        return args.host.switcher_label.?(args.host.context, args.row, args.width, pixels, w, h, scale);
    }
};

/// Shows a Cover Flow row in place of the panel. Nothing changes unless the
/// whole row and its label could be drawn.
fn presentRow(raw: [*c]Server, frame: [*c]const c.struct_native_card_row) callconv(.c) bool {
    const server: *Server = raw;
    const shell = of(server) orelse return false;
    const render = server.card_row orelse return false;
    const row = frame.*;
    if (!previews.allowed(server, true) or row.label == null or row.head >= server.head_count) return false;
    for ([_]*View{ &shell.switcher, &shell.switcher_row, &shell.switcher_label }) |view| if (view.buffer == null) {
        if (!shell.addView(view)) return false;
        show(nodeOf(view), false);
    };
    // One consumer at a time may borrow a window.
    shell.start_previews.clear();
    shell.chip_previews.clear();
    const image = render(server, &shell.switcher_card, frame) orelse return false;
    if (shell.label_id != row.label.*.id) {
        const box = row.label_area;
        const raster = Raster.forMenu(box, c.output_pixels(&server.heads[row.head], box)) orelse Raster{ .width = box.width, .height = box.height, .scale = 1 };
        var context: LabelPaint = .{ .host = shell.host, .row = row.label, .width = box.width };
        paintPhysical(&shell.switcher_label, box, raster, LabelPaint.paint, &context) catch return false;
        shell.label_id = row.label.*.id;
    }
    c.replace_image(&shell.switcher_row, image);
    c.rediwm_node_set_position(nodeOf(&shell.switcher_row), row.area.x, row.area.y);
    c.rediwm_buffer_set_source(shell.switcher_row.buffer, .{ .width = @floatFromInt(c.pixman_image_get_width(image)), .height = @floatFromInt(c.pixman_image_get_height(image)) });
    c.rediwm_buffer_set_dest_size(shell.switcher_row.buffer, row.area.width, row.area.height);
    shell.switcher_previews.clear();
    shell.preview_count = 0;
    show(nodeOf(&shell.switcher), false);
    if (shell.switcher_hub.buffer != null) show(nodeOf(&shell.switcher_hub), false);
    shell.switcher_visible = true;
    shell.row_visible = true;
    show(nodeOf(&shell.switcher_row), true);
    show(nodeOf(&shell.switcher_label), true);
    return true;
}

/// The label is painted again with the next row.
export fn desktop_switcher_label_changed(server: *Server) void {
    if (of(server)) |shell| shell.label_id = 0;
}

export fn desktop_switcher_draw(server: *Server, box: Box, rows: [*c]const c.struct_desktop_window, count: usize, total: usize, selected: usize) bool {
    const shell = of(server) orelse return false;
    if (server.locker != null or shell.host.switcher_paint == null or rows == null or count == 0 or total < count or selected >= total or box.width < 1 or box.height < 1) return false;
    if (shell.switcher.buffer == null and !shell.addView(&shell.switcher)) return false;
    const circular = rows[0].sector != null;
    const cards = if (circular) null else switcher_layout.sampled(box.width, total, rows[0].switcher_offset) orelse return false;
    if (circular) {
        if (count > shell.preview_requests.len or box.width != box.height) return false;
        for (rows[0..count], 0..) |row, i| {
            const s = row.sector orelse return false;
            if (s.*.width <= 0 or s.*.height <= 0) return false;
            shell.preview_requests[i] = .{ .id = row.id, .box = .{ .x = c.rediwm_node_coordinate(@as(i64, box.x) + s.*.x), .y = c.rediwm_node_coordinate(@as(i64, box.y) + s.*.y), .width = s.*.width, .height = s.*.height }, .polar = .{ .sector = s.*, .selected = row.active } };
        }
        shell.start_previews.clear();
        shell.chip_previews.clear();
        if (!shell.switcher_previews.syncPolar(server, shell.preview_requests[0..count])) return false;
    } else if (cards.?.count != count) return false;
    var context: SwitcherPaint = .{ .host = shell.host, .rows = rows, .count = count, .total = total, .selected = selected, .box = box };
    paintView(&shell.switcher, box, SwitcherPaint.paint, &context) catch {
        desktop_switcher_hide(server);
        return false;
    };
    if (circular and shell.host.switcher_hub != null) {
        const s = rows[0].sector.*;
        if (s.head >= server.head_count or (shell.switcher_hub.buffer == null and !shell.addView(&shell.switcher_hub))) {
            desktop_switcher_hide(server);
            return false;
        }
        const head = &server.heads[s.head];
        const raster = (if (head.pixels.width > 0 and head.pixels.height > 0) Raster.forMenu(box, c.output_pixels(head, box)) else null) orelse Raster{ .width = box.width, .height = box.height, .scale = 1 };
        paintPhysical(&shell.switcher_hub, box, raster, SwitcherPaint.hub, &context) catch {
            desktop_switcher_hide(server);
            return false;
        };
        c.rediwm_buffer_set_opacity(shell.switcher_hub.buffer, s.fade);
    }
    if (shell.switcher_hub.buffer != null) show(nodeOf(&shell.switcher_hub), circular);
    shell.hideRow();
    shell.switcher_visible = true;
    if (circular) {
        shell.preview_count = count;
        show(nodeOf(&shell.switcher), true);
        return true;
    }
    if (shell.preview_count != 0 and shell.preview_requests[0].polar != null) shell.switcher_previews.clear();
    shell.preview_count = if (count <= previews.max_cards) count else 0;
    for (0..shell.preview_count) |i| {
        shell.preview_requests[i] = .{ .id = rows[i].id, .linear_clip = .{ .origin = box.x, .width = box.width }, .box = .{
            .x = c.rediwm_node_coordinate(@as(i64, box.x) + cards.?.x(i) + 8),
            .y = c.rediwm_node_coordinate(@as(i64, box.y) + switcher_layout.card_top + 8),
            .width = 208,
            .height = 140,
        } };
    }
    show(nodeOf(&shell.switcher), true);
    return true;
}

export fn desktop_switcher_hide(server: *Server) void {
    const shell = of(server) orelse return;
    shell.switcher_visible = false;
    shell.hideRow();
    if (shell.switcher_hub.buffer != null) show(nodeOf(&shell.switcher_hub), false);
    shell.preview_count = 0;
    shell.switcher_previews.clear();
    if (shell.switcher.buffer != null) show(nodeOf(&shell.switcher), false);
}

fn paintPrompt(data: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
    const shell: *Shell = @ptrCast(@alignCast(data.?));
    return shell.host.guard_paint.?(shell.host.context, pixels, shell.prompt_box.width, shell.prompt_box.height);
}

fn deadline(data: ?*anyopaque) callconv(.c) c_int {
    const shell: *Shell = @ptrCast(@alignCast(data.?));
    if (shell.server.idle_probe != null) shell.server.idle_shell_timers +|= 1;
    if (shell.frame_awaited) shell.frames_shown = false;
    shell.dispatch(false, .shell_deadline);
    return 0;
}

fn workerReady(_: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
    const shell: *Shell = @ptrCast(@alignCast(data.?));
    if (shell.server.idle_probe != null) shell.server.idle_shell_workers +|= 1;
    shell.dispatch(true, .shell_worker);
    return 0;
}

fn idleReady(data: ?*anyopaque) callconv(.c) void {
    const shell: *Shell = @ptrCast(@alignCast(data.?));
    shell.idle = null;
    if (shell.server.idle_probe != null) shell.server.idle_shell_idles +|= 1;
    shell.dispatch(false, .shell_idle);
}

// Coalesces every change of one dispatch into a single step.
export fn desktop_changed(server: *Server) void {
    const shell = of(server) orelse return;
    if (shell.dispatch_active) {
        shell.followup_pending = true;
        return;
    }
    if (shell.idle != null) return;
    shell.idle = c.wl_event_loop_add_idle(c.wl_display_get_event_loop(server.display), idleReady, shell);
    if (shell.idle == null) fail(server);
}

// A display shows a new frame. The primary one is the clock of every shell
// animation; nothing wakes unless an animation waits for it.
export fn desktop_animation_presented(server: *Server, head: c_uint) void {
    // Each display is the clock of its own strip.
    if (comptime installed) if (@import("native_auto_layout.zig").motionPresented(server, head)) desktop_changed(server);
    const shell = of(server) orelse return;
    if (server.switcher_frame) |row| row(server.seat, c.ROW_SHOWN, head);
    if (head != 0) return;
    // A blur allocation can fail while drawing, after panel_step. Queue one
    // coalesced repaint to restore the theme fill even on an idle desktop.
    if ((shell.panel.backdrop.sigma > 0 or shell.menu.backdrop.sigma > 0) and
        !@import("native_backdrop.zig").backdrop_supported(server))
        desktop_changed(server);
    if (server.smoke_submitted) {
        server.smoke_submitted = false;
        if (shell.drift.presented() and server.failed == 0) desktop_changed(server);
    }
    shell.frames_shown = true;
    if (!shell.frame_awaited or server.failed != 0) return;
    shell.frame_awaited = false;
    desktop_changed(server);
}

export fn desktop_motion(server: *Server, layout_x: f64, layout_y: f64, inside: bool) void {
    const shell = of(server) orelse return;
    const x = layout_x - @as(f64, @floatFromInt(server.logical.x));
    const y = layout_y - @as(f64, @floatFromInt(server.logical.y));
    if (shell.inside == inside and (!inside or (shell.x == x and shell.y == y))) return;
    shell.inside = inside;
    shell.x = x;
    shell.y = y;
    shell.host.motion.?(shell.host.context, x, y, inside);
    desktop_changed(server);
}

export fn desktop_configure(server: *Server, host: ?*const Host) bool {
    const app = host orelse return true;
    const shell = of(server) orelse created: {
        // A partial desktop stays attached until desktop_finish.
        const new = alloc.create(Shell) catch return false;
        new.* = .{ .server = server, .host = app };
        server.desktop = @ptrCast(new);
        if (!new.create()) return false;
        break :created new;
    };
    _ = shell.update(false) catch return false;
    return true;
}

export fn desktop_finish(server: *Server) void {
    if (of(server)) |shell| shell.destroy();
}

export fn desktop_guard_changed(server: *Server) void {
    const shell = of(server) orelse return;
    if (!builtinLock(server)) return;
    shell.prompt_dirty = true;
    @import("native_repaint_origin.zig").emit(server, .shell_desktop_guard_changed);
}

export fn desktop_order(server: *Server) void {
    const shell = of(server) orelse return;
    if (shell.panel.buffer != null) shell.order();
}

export fn desktop_panel_motion(server: *Server, x: f64, y: f64, inside: bool) bool {
    if (server.desktop_input == null or server.locker != null) return false;
    const shell = of(server).?;
    const area = shell.menuHead().box;
    var changed = false;
    const hit = shell.host.panel_motion.?(shell.host.context, x - @as(f64, @floatFromInt(area.x)), y - @as(f64, @floatFromInt(area.y)), inside and (nodeOf(&shell.panel).enabled or shell.capturePickerOpen() or shell.xdgMenuHead() != null), &changed);
    if (changed) desktop_changed(server);
    return hit;
}

// Classify only the actual retained scene leaf. This does not ask the
// shell to update layout, set hover, or schedule a repaint.
export fn desktop_scene_hit_kind(server: *const Server, view: *const View) c.enum_desktop_scene_hit_kind {
    const shell = of(server) orelse return c.DESKTOP_HIT_OTHER;
    if (view == &shell.view) return c.DESKTOP_HIT_BACKGROUND;
    if (view == &shell.panel) return c.DESKTOP_HIT_PANEL;
    if (view == &shell.menu) return c.DESKTOP_HIT_MENU;
    return c.DESKTOP_HIT_OTHER;
}

// Select a visible window beneath the trusted picker, not beneath unrelated
// panels, layers or windows. Return only a stable map token and logical bounds.
export fn desktop_capture_window_at(server: *Server, head: u32, revision: u64, x: c_int, y: c_int, out: *c.struct_desktop_capture_window) bool {
    const shell = of(server) orelse return false;
    if (!shell.capturePickerOpen() or server.locker != null or revision != server.capture_layout_revision or head >= server.head_count or shell.menuHead().index != head) return false;
    const area = server.heads[head].box;
    if (x < 0 or y < 0 or x >= area.width or y >= area.height) return false;
    const px: f64 = @floatFromInt(area.x + x);
    const py: f64 = @floatFromInt(area.y + y);
    var link: *c.struct_wl_list = server.stack.prev;
    while (link != &server.stack) : (link = link.prev) {
        const view: *View = @fieldParentPtr("link", link);
        if (view.outputs == 0 or view == &shell.menu or view == &shell.menu_tip or view == &shell.scrim or view == &shell.osd or view == &shell.tooltip) continue;
        if (!c.rediwm_snap_contains(view.box, px, py)) continue;
        const surface: *c.struct_surface = view.surface orelse return false;
        const root: *c.struct_surface = surface.root orelse return false;
        if (!isWindow(root) or !c.window_visible(root) or root.map_id == 0) return false;
        const bounds = c.window_bounds(root);
        out.* = .{ .id = root.map_id, .x = bounds.x - area.x, .y = bounds.y - area.y, .width = bounds.width, .height = bounds.height };
        return true;
    }
    return false;
}

// The selector is a trusted shell overlay, not capture content. Keep its
// previously painted buffer hidden until the next menu paint, even if an
// unrelated notification becomes visible before a recorder's first frame.
export fn desktop_capture_picker_retire(server: *Server) void {
    const shell = of(server) orelse return;
    shell.clearSmoke();
    shell.menu_retired = true;
    shell.start_previews.clear();
    if (shell.menu.buffer != null) show(nodeOf(&shell.menu), false);
    if (shell.start_overlay.buffer != null) show(nodeOf(&shell.start_overlay), false);
    if (shell.menu_tip.buffer != null) show(nodeOf(&shell.menu_tip), false);
    if (shell.tooltip.buffer != null) show(nodeOf(&shell.tooltip), false);
    @import("native_repaint_origin.zig").emit(server, .shell_desktop_capture_picker_retire);
}
