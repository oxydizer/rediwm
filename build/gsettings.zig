//! `rediwm-gsettings`: the only program here that links GSettings. Settings
//! and both compositors run it for the system proxy, and the classic one for
//! the window controls of GTK apps.
const std = @import("std");
const Context = @import("context.zig").Context;

pub fn add(ctx: Context) *std.Build.Step.Compile {
    const b = ctx.b;
    const helper = b.addExecutable(.{
        .name = "rediwm-gsettings",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gsettings_main.zig"),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .link_libc = true,
        }),
    });
    helper.root_module.addImport("platform", ctx.platform_mod);
    helper.root_module.addImport("dbus", ctx.dbus_mod);
    inline for (.{ "gio-2.0", "gobject-2.0", "glib-2.0" }) |lib| helper.root_module.linkSystemLibrary(lib, .{});
    if (b.option(bool, "gsettings", "Install GTK window control and proxy integration") orelse true) b.installArtifact(helper);
    return helper;
}
