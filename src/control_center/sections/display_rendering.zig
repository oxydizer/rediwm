const Server = @import("../../Server.zig");
const save_jobs = @import("../../config_runtime/save_jobs.zig");
const std = @import("std");
const ui = @import("ui");
const i18n = @import("i18n");
const panel = @import("../panel.zig");
const selection = @import("../../server/renderer.zig");
const Backend = @import("config").types.RenderingBackend;
const Widget = ui.layout.Widget;

pub const Section = struct {
    cc: *panel.ControlCenter = undefined,
    list: ui.widgets.radio_list.List(3) = .{},
    children: [4]Widget = undefined,

    pub fn build(self: *Section, cc: *panel.ControlCenter) void {
        self.cc = cc;
        const server = cc.server;
        const availability = selection.available(server);
        const active = selection.name(server.renderer);
        // TRANSLATORS: Shown beside the graphics renderer currently running.
        const in_use = i18n.tr("(in use)");
        const choices = [3]ui.widgets.radio_list.Choice{
            .{ .name = "renderer_auto", .title = i18n.tr("Automatic"), .badge = i18n.tr("Recommended"), .description = i18n.tr("Select the best supported renderer.") },
            .{
                .name = "renderer_vulkan",
                .title = i18n.tr("Vulkan"),
                .badge = i18n.tr("Experimental"),
                .description = switch (availability) {
                    .supported => i18n.tr("Modern graphics interface for current hardware."),
                    .unsupported => i18n.tr("Not available on this system"),
                    .pending => i18n.tr("Checking Vulkan support…"),
                    .unknown => i18n.tr("Could not check Vulkan support. Startup will check it before use."),
                },
                .active_label = if (std.mem.eql(u8, active, "vulkan")) in_use else "",
                .enabled = availability == .supported or availability == .unknown,
            },
            .{
                .name = "renderer_gles2",
                .title = i18n.tr("OpenGL ES 2.0"),
                .description = i18n.tr("Compatibility with older graphics hardware."),
                .active_label = if (std.mem.eql(u8, active, "gles2")) in_use else "",
            },
        };
        self.children = .{
            panel.sectionTitle(i18n.tr("Graphics & Rendering")),
            panel.label(i18n.tr("Rendering backend"), panel.palette().app_text_size, false),
            self.list.build(choices, @backingInt(server.config.compositor.renderer), panel.palette(), self, changed),
            panel.label(self.status(), panel.palette().settings_description_size, true),
        };
    }

    fn status(self: *const Section) []const u8 {
        const server = self.cc.server;
        const setting = server.config.compositor.renderer;
        if (server.renderer_fallback and setting != .gles2)
            return i18n.tr("Vulkan didn't start, so OpenGL ES 2.0 is in use.");
        if (server.environ.getPosix("WLR_RENDERER") != null) {
            return if (server.renderer.isGles2()) i18n.tr("In use: OpenGL ES 2.0. WLR_RENDERER overrides the saved setting.") else i18n.tr("In use: Vulkan. WLR_RENDERER overrides the saved setting.");
        }
        if (server.renderer.isGles2()) {
            if (setting == .vulkan) return i18n.tr("In use: OpenGL ES 2.0. Vulkan starts the next time you sign in.");
            return i18n.tr("In use: OpenGL ES 2.0. Changes apply the next time you sign in.");
        }
        if (setting == .gles2) return i18n.tr("In use: Vulkan. The new setting applies the next time you sign in.");
        return i18n.tr("In use: Vulkan. Changes apply the next time you sign in.");
    }

    fn changed(owner: ?*anyopaque, index: usize) void {
        const self: *Section = @ptrCast(@alignCast(owner.?));
        if (index >= self.list.rows.len or self.list.rows[index].kind.row.state == .disabled) return;
        const setting: Backend = @fromBackingInt(@intCast(index));
        const server = self.cc.server;
        save_jobs.queue(server, @import("config").setting_save.saveCompositor, .{ "renderer", setting }, .{ .reload = true, .done = renderingSaved }) catch |err|
            renderingSaved(server, err);
    }
};

fn renderingSaved(server: *Server, result: anyerror!void) void {
    if (result) |_| {} else |err| {
        std.log.warn("could not save rendering backend: {}", .{err});
    }
    if (server.input.open_control_center) |cc| cc.refresh();
}
