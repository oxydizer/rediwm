const Server = @import("../Host.zig");
const save_jobs = @import("../../config_runtime/save_jobs.zig");
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const panel = @import("../panel.zig");
const Backend = @import("config").types.RenderingBackend;
const State = @import("../../ipc/protocol_settings.zig").State;
const rendering_policy = @import("rendering_policy.zig");
const Widget = ui.layout.Widget;

pub const Section = struct {
    cc: *panel.ControlCenter = undefined,
    list: ui.widgets.radio_list.List(3) = .{},
    children: [4]Widget = undefined,

    pub fn build(self: *Section, cc: *panel.ControlCenter) void {
        self.cc = cc;
        const server = cc.server;
        const native = launcherControlled(&server.state);
        const active_vulkan = server.state.renderer == .vulkan;
        const saved: rendering_policy.Choice = switch (server.config.compositor.renderer) {
            .auto => .auto,
            .vulkan => .vulkan,
            .gles2 => .gles2,
        };
        const view = rendering_policy.resolve(native, active_vulkan, server.state.vulkan_available, saved);
        // TRANSLATORS: Shown beside the graphics renderer currently running.
        const in_use = i18n.tr("(in use)");
        const choices = [3]ui.widgets.radio_list.Choice{
            .{ .name = "renderer_auto", .title = i18n.tr("Automatic"), .badge = if (native) "" else i18n.tr("Recommended"), .description = i18n.tr("Select the best supported renderer."), .enabled = view.editable },
            .{
                .name = "renderer_vulkan",
                .title = i18n.tr("Vulkan"),
                .badge = i18n.tr("Experimental"),
                .description = switch (view.vulkan) {
                    .available => i18n.tr("Modern graphics interface for current hardware."),
                    .unavailable => i18n.tr("Not available on this system"),
                    .untested => i18n.tr("Vulkan has not been tested in this session."),
                },
                .active_label = if (active_vulkan) in_use else "",
                .enabled = view.editable and view.vulkan == .available,
            },
            .{
                .name = "renderer_gles2",
                .title = i18n.tr("OpenGL ES 2.0"),
                .description = i18n.tr("Compatibility with older graphics hardware."),
                .active_label = if (!active_vulkan) in_use else "",
                .enabled = view.editable,
            },
        };
        self.children = .{
            panel.sectionTitle(i18n.tr("Graphics & Rendering")),
            panel.label(i18n.tr("Rendering backend"), panel.palette().app_text_size, false),
            self.list.build(choices, @backingInt(view.selected), panel.palette(), self, changed),
            panel.label(self.status(), panel.palette().settings_description_size, true),
        };
    }

    fn status(self: *const Section) []const u8 {
        const server = self.cc.server;
        const setting = server.config.compositor.renderer;
        if (launcherControlled(&server.state)) return i18n.tr("The native session launcher selects the renderer.");
        if (server.state.renderer_fallback and setting != .gles2)
            return i18n.tr("Vulkan didn't start, so OpenGL ES 2.0 is in use.");
        if (server.state.renderer_forced) {
            return if (server.state.renderer == .gles2) i18n.tr("In use: OpenGL ES 2.0. WLR_RENDERER overrides the saved setting.") else i18n.tr("In use: Vulkan. WLR_RENDERER overrides the saved setting.");
        }
        if (server.state.renderer == .gles2) {
            if (setting == .vulkan) return i18n.tr("In use: OpenGL ES 2.0. Vulkan starts the next time you sign in.");
            return i18n.tr("In use: OpenGL ES 2.0. Changes apply the next time you sign in.");
        }
        if (setting == .gles2) return i18n.tr("In use: Vulkan. The new setting applies the next time you sign in.");
        return i18n.tr("In use: Vulkan. Changes apply the next time you sign in.");
    }

    fn changed(owner: ?*anyopaque, index: usize) void {
        const self: *Section = @ptrCast(@alignCast(owner.?));
        if (launcherControlled(&self.cc.server.state)) return;
        if (index >= self.list.rows.len or self.list.rows[index].kind.row.state == .disabled) return;
        const setting: Backend = @fromBackingInt(@intCast(index));
        const server = self.cc.server;
        save_jobs.queue(server, @import("config").setting_save.saveCompositor, .{ "renderer", setting }, .{ .reload = true, .done = renderingSaved }) catch |err|
            renderingSaved(server, err);
    }
};

fn launcherControlled(state: *const State) bool {
    const diagnostics = state.diagnostics orelse return false;
    return rendering_policy.launcherControlled(diagnostics.backend);
}

fn renderingSaved(server: *Server, result: anyerror!void) void {
    if (result) |_| {} else |err| {
        std.log.warn("could not save rendering backend: {}", .{err});
    }
    if (server.input.open_control_center) |cc| cc.refresh();
}
