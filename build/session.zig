//! The login session supervisor, the display manager and the accounts helper.

const std = @import("std");
const Context = @import("context.zig").Context;

pub const Session = struct {
    session_supervisor: *std.Build.Step.Compile,
    dm_ipc_mod: *std.Build.Module,
    ws_mod: *std.Build.Module,
};

/// rediwm-session, rediwm-dm and the accounts helper. The first two are always
/// described (tests and other steps name them). Installation needs `login_session`;
/// the DM additionally needs `display_manager`, so FreeBSD can build just the supervisor.
pub fn add(ctx: Context) Session {
    const b = ctx.b;
    const target = ctx.target;
    const optimize = ctx.optimize;
    const use_llvm = ctx.use_llvm;
    const session_supervisor = supervisor(ctx, false, false, false, false);
    b.step("login-session", "Build the login supervisor").dependOn(&session_supervisor.step);
    if (ctx.login_session) b.installArtifact(session_supervisor);

    const restart = b.addExecutable(.{
        .name = "rediwm-restart",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/session_restart.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    restart.root_module.addImport("install_paths", ctx.layout.options);
    restart.root_module.addImport("platform", ctx.platform_mod);
    b.installArtifact(restart);

    const dm_ipc_mod = b.createModule(.{
        .root_source_file = b.path("src/session/dm_ipc.zig"),
        .target = target,
        .optimize = optimize,
    });
    const ws_mod = b.createModule(.{
        .root_source_file = b.path("src/session/wayland_sessions.zig"),
        .target = target,
        .optimize = optimize,
    });

    dm_ipc_mod.addImport("c", ctx.c.libc);
    ws_mod.addImport("c", ctx.c.libc);
    ws_mod.addImport("install_paths", ctx.layout.options);

    const daemon = b.addExecutable(.{
        .name = "rediwm-dm",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/dm/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    daemon.root_module.addImport("install_paths", ctx.layout.options);
    daemon.root_module.addImport("c", ctx.c.libc);
    daemon.root_module.addImport("platform", ctx.platform_mod);
    daemon.root_module.addImport("dm_ipc", dm_ipc_mod);
    daemon.root_module.addImport("wayland_sessions", ws_mod);
    daemon.root_module.linkSystemLibrary("pam", .{});
    daemon.root_module.addCSourceFile(.{ .file = b.path("src/dm/pam.c"), .flags = &.{"-std=c11"} });
    daemon.root_module.addCSourceFile(.{ .file = b.path("src/secret_service/login_relay.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
    if (ctx.display_manager and ctx.login_session) b.installArtifact(daemon);
    if (target.result.os.tag == .linux) {
        const vault_pam = b.addLibrary(.{
            .name = "pam_rediwm_vault",
            .linkage = .dynamic,
            .root_module = b.createModule(.{ .target = target, .optimize = .fast, .link_libc = true, .sanitize_c = .off }),
        });
        vault_pam.root_module.addCSourceFile(.{ .file = b.path("src/dm/pam_vault_capture.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
        vault_pam.root_module.linkSystemLibrary("pam", .{});
        const install_vault_pam = b.addInstallArtifact(vault_pam, .{
            .dest_dir = .{ .override = .lib },
            .dest_sub_path = "rediwm/pam_rediwm_vault.so",
            .dylib_symlinks = false,
        });
        if (ctx.display_manager and ctx.login_session) b.getInstallStep().dependOn(&install_vault_pam.step);
        b.step("pam-vault-adapter", "Build the optional local PAM vault capture adapter").dependOn(&install_vault_pam.step);
    }
    b.step("rediwm-dm", "Build the display manager").dependOn(&daemon.step);

    const accounts_helper = b.addExecutable(.{
        .name = "rediwm-accounts-helper",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/accounts_helper/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    accounts_helper.root_module.addImport("c", ctx.c.libc);
    accounts_helper.root_module.addImport("install_paths", ctx.layout.options);
    accounts_helper.root_module.addImport("wayland_sessions", ws_mod);
    accounts_helper.root_module.addImport("accounts_validation", b.createModule(.{
        .root_source_file = b.path("src/accounts/validation.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const dm_config = b.createModule(.{
        .root_source_file = b.path("src/dm/config.zig"),
        .target = target,
        .optimize = optimize,
    });
    dm_config.addImport("install_paths", ctx.layout.options);
    accounts_helper.root_module.addImport("dm_config", dm_config);
    b.installArtifact(accounts_helper);
    b.step("accounts-helper", "Build the privileged account-management helper").dependOn(&accounts_helper.step);
    return .{ .session_supervisor = session_supervisor, .dm_ipc_mod = dm_ipc_mod, .ws_mod = ws_mod };
}

pub fn supervisor(ctx: Context, comptime native: bool, xwayland: bool, kms: bool, gles_default: bool) *std.Build.Step.Compile {
    const b = ctx.b;
    const session_supervisor = b.addExecutable(.{
        .name = if (native) "rediwm-native-session" else "rediwm-session",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/session_main.zig"),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .link_libc = true,
        }),
        .use_llvm = ctx.use_llvm,
        .use_lld = ctx.use_llvm,
    });
    const options = b.addOptions();
    options.addOption(bool, "native", native);
    options.addOption(bool, "xwayland", xwayland);
    options.addOption(bool, "kms", kms);
    options.addOption(bool, "gles_default", gles_default);
    session_supervisor.root_module.addOptions("session_options", options);
    ctx.commonImports(session_supervisor.root_module);
    session_supervisor.root_module.addImport("dbus", ctx.dbus_mod);
    session_supervisor.root_module.addImport("wayland", ctx.wayland);
    session_supervisor.root_module.linkSystemLibrary("wayland-server", .{});
    if (!native and ctx.wlroots_prefix != null) session_supervisor.root_module.addRPathSpecial("$ORIGIN/../lib/rediwm");
    return session_supervisor;
}
