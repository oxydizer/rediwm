// Event-loop adapter for the production desktop App. The desktop owns
// ordinary scene buffers: one beneath all client surfaces, then the panel,
// its menu and the lock prompt.
const std = @import("std");
const c = @import("native_scene");
const isWindow = @import("native_surface_role.zig").isWindow;
const windows = @import("native_shell_windows.zig");
const Origin = @import("native_repaint_origin.zig");
const alloc = std.heap.c_allocator;
const Server = c.struct_server;
const Host = c.struct_desktop_host;
const View = c.struct_scene_view;
const Box = c.struct_rediwm_snap;
const Node = c.struct_rediwm_node;
const Paint = *const fn (?*anyopaque, [*c]u32) callconv(.c) bool;
const xwayland = @hasDecl(c, "xwm_init");
const PanelStats = @import("ipc/protocol.zig").PanelStatsData;
const empty_panel_stats: PanelStats = .{ .paints = 0, .allocated_bytes = 0, .reused_bytes = 0, .paint_ns = 0 };

comptime {
    _ = windows;
}

const Shell = struct {
    server: *Server,
    host: *const Host,
    view: View = .{},
    panel: View = .{},
    menu: View = .{},
    menu_stats: PanelStats = empty_panel_stats,
    bar_stats: PanelStats = empty_panel_stats,
    bar_pixels: u64 = 0,
    switcher: View = .{},
    switcher_visible: bool = false,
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
    menu_retired: bool = false,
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
        if (host.osd_step != null and host.osd_paint != null and self.addView(&self.osd)) server.osd_view = &self.osd;
        if (host.tooltip_step != null and host.tooltip_paint != null and host.tooltip_visible != null and self.addView(&self.tooltip)) server.tooltip_view = &self.tooltip;
        const loop = c.wl_display_get_event_loop(server.display);
        const fd = host.start.?(host.context, loop, server);
        if (fd < 0) return false;
        server.desktop_input = host;
        if (!c.security_init(server) or !c.foreign_init(server) or !c.lock_init(server) or !c.capture_init(server)) return false;
        if (xwayland) {
            if ((host.xwayland_fd >= 0 or host.start_x11 != null) and !c.xwm_init(server)) return false;
        }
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
        var panel: c.struct_panel_box = .{ .repaint_probe = server.causal_origin != null };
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
        var osd_dirty = false;
        if (self.osd.buffer != null) {
            var osd: c.struct_osd_box = .{};
            var osd_delay: c_int = 0;
            osd_dirty = host.osd_step.?(host.context, &osd, &osd_delay);
            if (osd_delay > 0 and (delay == 0 or delay > osd_delay)) delay = osd_delay;
            const area_osd = within(primary, osd.x, osd.y, osd.width, osd.height);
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
        if (server.idle_probe != null and delay > 0 and delay <= 16) server.idle_short_arms +|= 1;
        if (c.wl_event_source_timer_update(self.timer, delay) < 0) return error.Failed;

        const bar = within(primary, panel.x, panel.y, panel.width, panel.height);
        const menu = within(self.menuHead().box, panel.menu_x, panel.menu_y, panel.menu_width, panel.menu_height);
        if (bar_dirty) {
            try paintViewMeasured(&self.panel, bar, host.panel_paint.?, host.context, &self.bar_stats);
            if (bar.width > 0 and bar.height > 0)
                self.bar_pixels +|= @as(u64, @intCast(bar.width)) * @as(u64, @intCast(bar.height));
            try paintViewMeasured(&self.menu, menu, host.menu_paint.?, host.context, &self.menu_stats);
            self.menu_retired = false;
            self.panel_visible = panel.width > 0 and panel.height > 0;
        } else {
            c.rediwm_node_set_position(nodeOf(&self.panel), bar.x, bar.y);
            c.rediwm_node_set_position(nodeOf(&self.menu), menu.x, menu.y);
        }
        if (dirty) {
            try paintView(&self.view, server.logical, host.paint.?, host.context);
        } else c.rediwm_node_set_position(nodeOf(&self.view), server.logical.x, server.logical.y);
        if (server.causal_origin != null) {
            self.repaint_detail = panel.repaint_detail;
            if (bar_dirty) self.repaint_detail |= Origin.detailBit(.panel);
            if (dirty) self.repaint_detail |= Origin.detailBit(.desktop);
            if (osd_dirty) self.repaint_detail |= Origin.detailBit(.osd);
            if (tooltip_dirty) self.repaint_detail |= Origin.detailBit(.tooltip);
        }
        return dirty or bar_dirty or osd_dirty or tooltip_dirty;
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

    fn hidePrompt(self: *Shell) void {
        if (self.prompt.buffer != null) c.rediwm_node_set_enabled(nodeOf(&self.prompt), false);
        self.server.guard_view = null;
    }

    // A missing prompt (including allocation failure) leaves the opaque guard
    // in place. No ordinary desktop buffer is admitted to the locked scene.
    fn orderPrompt(self: *Shell) void {
        const server = self.server;
        if (!builtinLock(server) or self.host.guard_paint == null or server.head_count == 0) return self.hidePrompt();
        if (self.prompt.buffer == null and !self.addView(&self.prompt)) return;
        const area = server.heads[0].box;
        if (server.guard_view != null and !self.prompt_dirty and std.meta.eql(self.prompt_box, area)) return;
        self.prompt_box = area;
        paintView(&self.prompt, area, paintPrompt, self) catch return self.hidePrompt();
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
        show(nodeOf(&self.panel), visible);
        self.orderScrim(visible);
        const menu_visible = if (self.host.menu_visible) |present| present(self.host.context) else self.host.menu_open.?(self.host.context);
        show(nodeOf(&self.menu), !self.menu_retired and self.server.locker == null and (visible or self.capturePickerOpen() or self.xdgMenuHead() != null) and menu_visible);
        if (self.server.locker != null) self.osd_visible = false;
        if (self.osd.buffer != null) show(nodeOf(&self.osd), self.osd_visible and self.server.locker == null);
        if (self.tooltip.buffer != null) show(nodeOf(&self.tooltip), self.tooltip_visible and self.server.locker == null and self.host.tooltip_visible.?(self.host.context));
        if (self.switcher.buffer != null) {
            const valid = if (self.server.switcher_valid) |check| self.server.seat != null and check(self.server.seat) else false;
            if (!valid or self.server.locker != null) self.switcher_visible = false;
            show(nodeOf(&self.switcher), self.switcher_visible);
        }
    }

    fn destroy(self: *Shell) void {
        const server = self.server;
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
        server.osd_view = null;
        server.tooltip_view = null;
        for ([_]*View{ &self.prompt, &self.switcher, &self.tooltip, &self.osd, &self.menu, &self.scrim, &self.panel, &self.view }) |view| {
            if (view.buffer != null) c.rediwm_node_destroy(nodeOf(view));
        }
        alloc.destroy(self);
        server.desktop = null;
    }
};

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
    return server.locker != null and server.locker.*.origin == c.LOCK_BUILTIN;
}

fn paintView(view: *View, box: Box, paint: Paint, context: ?*anyopaque) error{Failed}!void {
    return paintViewMeasured(view, box, paint, context, null);
}

fn paintViewMeasured(view: *View, box: Box, paint: Paint, context: ?*anyopaque, stats: ?*PanelStats) error{Failed}!void {
    if (box.width < 1 or box.height < 1) return c.rediwm_node_set_enabled(nodeOf(view), false);
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, box.width, box.height, null, 0) orelse return error.Failed;
    defer _ = c.pixman_image_unref(image);
    if (stats) |counter| {
        counter.allocated_bytes +|= @as(u64, @intCast(c.pixman_image_get_stride(image))) *| @as(u64, @intCast(box.height));
    }
    const clock = @import("platform").clock;
    const before = if (stats != null) clock.monotonicNs() else 0;
    if (!paint(context, c.pixman_image_get_data(image))) return error.Failed;
    if (stats) |counter| {
        counter.paints +|= 1;
        counter.paint_ns +|= clock.monotonicNs() -| before;
        // Each successful native menu paint receives a fresh Pixman allocation.
        // No reused-byte counter is incremented until that path really exists.
    }
    c.rediwm_node_set_position(nodeOf(view), box.x, box.y);
    c.replace_image(view, image);
    c.rediwm_buffer_set_source(view.buffer, .{ .width = @floatFromInt(box.width), .height = @floatFromInt(box.height) });
    c.rediwm_buffer_set_dest_size(view.buffer, box.width, box.height);
}

const SwitcherPaint = struct {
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

export fn desktop_switcher_draw(server: *Server, box: Box, rows: [*c]const c.struct_desktop_window, count: usize, total: usize, selected: usize) bool {
    const shell = of(server) orelse return false;
    if (server.locker != null or shell.host.switcher_paint == null or rows == null or count == 0 or total < count or selected >= total or box.width < 1 or box.height < 1) return false;
    if (shell.switcher.buffer == null and !shell.addView(&shell.switcher)) return false;
    var context: SwitcherPaint = .{ .host = shell.host, .rows = rows, .count = count, .total = total, .selected = selected, .box = box };
    paintView(&shell.switcher, box, SwitcherPaint.paint, &context) catch {
        desktop_switcher_hide(server);
        return false;
    };
    shell.switcher_visible = true;
    show(nodeOf(&shell.switcher), true);
    return true;
}

export fn desktop_switcher_hide(server: *Server) void {
    const shell = of(server) orelse return;
    shell.switcher_visible = false;
    if (shell.switcher.buffer != null) show(nodeOf(&shell.switcher), false);
}

fn paintPrompt(data: ?*anyopaque, pixels: [*c]u32) callconv(.c) bool {
    const shell: *Shell = @ptrCast(@alignCast(data.?));
    return shell.host.guard_paint.?(shell.host.context, pixels, shell.prompt_box.width, shell.prompt_box.height);
}

fn deadline(data: ?*anyopaque) callconv(.c) c_int {
    const shell: *Shell = @ptrCast(@alignCast(data.?));
    if (shell.server.idle_probe != null) shell.server.idle_shell_timers +|= 1;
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
        if (view.outputs == 0 or view == &shell.menu or view == &shell.scrim or view == &shell.osd or view == &shell.tooltip) continue;
        if (!c.rediwm_snap_contains(view.box, px, py)) continue;
        const surface: *c.struct_surface = view.surface orelse return false;
        const root: *c.struct_surface = surface.root orelse return false;
        if (!isWindow(root) or !c.window_visible(root) or root.map_id == 0 or root.window_zoom != 0) return false;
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
    shell.menu_retired = true;
    if (shell.menu.buffer != null) show(nodeOf(&shell.menu), false);
    if (shell.tooltip.buffer != null) show(nodeOf(&shell.tooltip), false);
    @import("native_repaint_origin.zig").emit(server, .shell_desktop_capture_picker_retire);
}

// Identify only compositor leaves actually owned by this Shell. Callers
// must obtain the hit from the shared native scene resolver first.
pub fn inspectionRole(server: *const Server, view: *const View) []const u8 {
    const shell = of(server) orelse return "compositor";
    if (view == &shell.view) return "desktop";
    if (view == &shell.panel) return "taskbar";
    if (view == &shell.menu) return "panel";
    if (view == &shell.switcher) return "switcher";
    return "compositor";
}

// Counters cover real compositor-owned menu raster work, not unrelated client
// Settings windows, lock prompts or taskbar/dock paint.
pub fn panelStats(server: *const Server, reset: bool) !PanelStats {
    const shell = of(server) orelse return error.Unavailable;
    if (reset) shell.menu_stats = empty_panel_stats;
    return shell.menu_stats;
}

pub const PerformancePaints = struct {
    menu: PanelStats,
    taskbar: PanelStats,
    taskbar_pixels: u64,
};

pub fn performancePaints(server: *const Server, reset: bool) !PerformancePaints {
    const shell = of(server) orelse return error.Unavailable;
    if (reset) {
        shell.menu_stats = empty_panel_stats;
        shell.bar_stats = empty_panel_stats;
        shell.bar_pixels = 0;
    }
    return .{ .menu = shell.menu_stats, .taskbar = shell.bar_stats, .taskbar_pixels = shell.bar_pixels };
}

/// Attached compositor UI raster. Dimensions and stride come from the
/// committed Pixman image. No pixel bytes are copied.
pub const UiRaster = struct {
    width: u32,
    height: u32,
    stride: u32,
    scale: f32,
};

pub const UiLeaf = enum { taskbar, menu };

fn imageRaster(image: *c.pixman_image_t, scale: u32) !UiRaster {
    if (c.pixman_image_get_format(image) != c.PIXMAN_a8r8g8b8) return error.Unsupported;
    const width = c.pixman_image_get_width(image);
    const height = c.pixman_image_get_height(image);
    const stride = c.pixman_image_get_stride(image);
    if (width < 1 or height < 1 or @as(i64, stride) < @as(i64, width) * 4) return error.BufferNotAttached;
    if (scale == 0 or scale > std.math.maxInt(u16) * c.SCALE_UNIT) return error.Unavailable;
    return .{
        .width = @intCast(width),
        .height = @intCast(height),
        .stride = @intCast(stride),
        .scale = @as(f32, @floatFromInt(scale)) / @as(f32, @floatFromInt(c.SCALE_UNIT)),
    };
}

/// The leaf must be enabled on the named output. A hidden node keeps its
/// previous image and is not reported.
pub fn visibleUiRaster(server: *const Server, leaf: UiLeaf, output: ?[]const u8) !UiRaster {
    const shell = of(server) orelse return error.Unavailable;
    if (server.head_count == 0) return error.NoOutput;
    const head_index: usize = if (output) |name| blk: {
        for (server.heads[0..server.head_count], 0..) |*head, index| {
            if (std.mem.eql(u8, name, std.mem.sliceTo(&head.mode.name, 0))) break :blk index;
        }
        return error.NoOutput;
    } else 0;
    const home: usize = switch (leaf) {
        .taskbar => 0,
        .menu => shell.menuHead().index,
    };
    if (home >= server.head_count or head_index != home) return error.WrongOutput;
    const view = switch (leaf) {
        .taskbar => &shell.panel,
        .menu => &shell.menu,
    };
    const buffer: *c.struct_rediwm_buffer = view.buffer orelse return error.BufferNotAttached;
    if (!buffer.node.enabled) return error.Hidden;
    const image = buffer.image orelse return error.BufferNotAttached;
    return imageRaster(image, server.heads[head_index].mode.scale);
}

test "native read IPC attached ui raster uses pixman geometry and refuses a non-argb image" {
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 20, 10, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(image);
    const raster = try imageRaster(image, 2 * c.SCALE_UNIT);
    try std.testing.expectEqual(@as(u32, 20), raster.width);
    try std.testing.expectEqual(@as(u32, 10), raster.height);
    try std.testing.expect(raster.stride >= 80);
    try std.testing.expectApproxEqAbs(@as(f32, 2), raster.scale, 0.001);
    const solid = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 4, 4, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(solid);
    try std.testing.expectError(error.Unsupported, imageRaster(solid, c.SCALE_UNIT));
    try std.testing.expectError(error.Unavailable, imageRaster(image, 0));
}
