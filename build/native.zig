//! Assemble the independent native C backend and the production Zig desktop.
const std = @import("std");
const support = @import("support.zig");

pub const Renderer = enum { pixman, gles, vulkan };

pub fn add(b: *std.Build, module: *std.Build.Module, renderer: Renderer, xwayland: bool, use_llvm: bool, sysconfdir: []const u8) void {
    const kms = b.option(bool, "native-kms", "Include the experimental DRM and libseat output") orelse false;
    const auth = b.option(bool, "native-auth", "Enable local PAM unlock for the native desktop") orelse false;
    const options = b.addOptions();
    options.addOption(bool, "auth", auth);
    if (auth) support.addSessionAuth(b, module, sysconfdir);
    options.addOption(bool, "kms", kms);
    options.addOption(bool, "xwayland", xwayland);
    module.addOptions("native_options", options);
    const host = b.graph.host.result;
    const target = module.resolved_target.?;
    const make = if (host.os.tag == .freebsd) "gmake" else "make";
    const archive = b.addSystemCommand(&.{ make, "-C" });
    archive.addDirectoryArg(b.path("src/native"));
    // Keep the C flags in the archive cache key and emit machine code even
    // if the host package builder enables GCC link-time optimization.
    const flags = b.graph.environ_map.get("CFLAGS") orelse "";
    // Make does not inherit Zig's optimization mode. Put explicit package
    // flags last so distributors can still override the default.
    const optimization = switch (module.optimize.?) {
        .Debug => "",
        .ReleaseSafe => "-O2",
        .ReleaseFast => "-O3",
        .ReleaseSmall => "-Os",
    };
    archive.addArg(b.fmt("CFLAGS={s} {s} -fno-lto", .{ optimization, flags }));
    // An external make otherwise compiles the archive for the build host.
    if (target.result.os.tag != host.os.tag or target.result.cpu.arch != host.cpu.arch) {
        const triple = target.query.zigTriple(b.allocator) catch @panic("OOM");
        archive.addArg(b.fmt("CC=zig cc -target {s}", .{triple}));
    }
    archive.addArgs(&.{ "archive", b.fmt("renderer={s}", .{@tagName(renderer)}) });
    const objects = archive.addOutputDirectoryArg2("native", .{ .prefix = "out=", .make_absolute = true });
    for ([_][]const u8{
        "native/color.c",        "native/color.h",
        "native/color_pixels.c", "shaders/matrices.glsl",
        "native/layer.c",        "native/layer.h",
        "native/popup.c",        "native/popup.h",
        "native/output.c",       "native/output.h",
        "native/window.c",       "native/window.h",
        "native/Makefile",       "native/server.c",
        "native/server.h",       "native/tree.c",
        "native/protocols.h",    "native/viewport.c",
        "native/presentation.c", "native/desktop.c",
        "native/capture.c",      "native/capture.h",
        "native/lock.c",         "native/lock.h",
        "native/security.c",     "native/foreign.c",
        "native/desktop.h",      "native/nested.c",
        "native/cursor.c",       "native/cursor.h",
        "native/activation.c",   "native/activation.h",
        "native/drag.c",         "native/drag.h",
        "native/clipboard.c",    "native/clipboard.h",
        "native/text_input.c",   "native/text_input.h",
        "native/touch.c",        "native/touch.h",
        "native/pointer.c",      "native/pointer.h",
        "native/idle.c",         "native/seat_internal.h",
        "native/seat.c",         "native/seat.h",
        "node.c",                "node_core.h",
        "node_attachment.h",     "scene_graph.h",
        "scene_sector.h",        "surface_layout.h",
        "surface_transform.h",   "native/dialog.c",
    }) |name| archive.addFileInput(b.path(b.fmt("src/{s}", .{name})));
    archive.addFileInput(b.path("src/native/scale.c"));
    archive.addFileInput(b.path("src/native/pacing.c"));
    archive.addFileInput(b.path("src/native/damage.c"));
    archive.addFileInput(b.path("protocol/wlr-layer-shell-unstable-v1.xml"));
    if (renderer != .pixman) {
        archive.addFileInput(b.path("src/scene_quad.h"));
        archive.addFileInput(b.path("src/native/texture_mapping.h"));
        archive.addFileInput(b.path("tools/scene_shaders.py"));
        archive.addDirectoryArg2(b.path("src/shaders"), .{ .prefix = "shader_dir=", .make_absolute = true });
    }
    if (renderer == .vulkan) {
        archive.addFileInput(b.path("src/vk/pipeline_build.h"));
        archive.addFileInput(b.path("src/vk/dma_layout.h"));
        archive.addFileInput(b.path("src/native/vulkan.c"));
        archive.addFileInput(b.path("src/native/vulkan.h"));
        archive.addFileInput(b.path("src/native/vulkan_dma.h"));
        archive.addFileInput(b.path("src/native/vulkan_dma.c"));
        module.linkSystemLibrary("vulkan", .{});
    }
    if (renderer != .pixman) {
        for ([_][]const u8{
            "native/dmabuf.c",     "native/dmabuf.h",     "native/sync.c",          "native/sync.h",
            "native/nested_dma.c", "native/nested_dma.h", "platform/dmabuf_sync.h",
        }) |name| archive.addFileInput(b.path(b.fmt("src/{s}", .{name})));
        inline for (.{ "libdrm", "gbm" }) |lib| module.linkSystemLibrary(lib, .{});
    }
    if (renderer == .gles) {
        for ([_][]const u8{
            "native/gles.c", "native/gles.h", "scene_dma_image.h", "scene_program_build.h", "scene_pass_uniform.h",
        }) |name| archive.addFileInput(b.path(b.fmt("src/{s}", .{name})));
        inline for (.{ "egl", "glesv2" }) |lib| module.linkSystemLibrary(lib, .{});
    }
    if (xwayland) {
        archive.addArg("xwayland=1");
        archive.addFileInput(b.path("src/native/xwm.c"));
        archive.addFileInput(b.path("src/native/xlaunch.c"));
        module.linkSystemLibrary("Xau", .{});
        archive.addFileInput(b.path("src/native/xselection.c"));
        archive.addFileInput(b.path("src/native/xselection.h"));
        module.linkSystemLibrary("xcb-xfixes", .{});
        module.linkSystemLibrary("xcb", .{});
        module.linkSystemLibrary("xcb-composite", .{});
    }
    if (kms) {
        archive.addArg("kms=1");
        if (renderer != .pixman) {
            archive.addFileInput(b.path("src/native/kms_hdr.c"));
            archive.addFileInput(b.path("src/native/kms_hdr.h"));
            archive.addFileInput(b.path("src/native/kms_gpu.c"));
            archive.addFileInput(b.path("src/native/kms_gpu.h"));
        }
        archive.addFileInput(b.path("src/native/kms.c"));
        archive.addFileInput(b.path("src/native/kms_connectors.c"));
        archive.addFileInput(b.path("src/native/kms_connectors.h"));
        archive.addFileInput(b.path("src/native/direct_input.c"));
        archive.addFileInput(b.path("src/native/direct_input.h"));
        archive.addFileInput(b.path("src/native/direct_pointer.c"));
        archive.addFileInput(b.path("src/native/direct_pointer.h"));
        archive.addFileInput(b.path("src/native/direct_motion.h"));
        archive.addFileInput(b.path("src/native/direct_touch.c"));
        archive.addFileInput(b.path("src/native/direct_touch.h"));
        module.addImport("c_libinput", support.cHeader(b, target, module.optimize.?, b.path("src/c/libinput.h"), &.{ "libinput", "libudev" }));
        if (renderer == .pixman) module.linkSystemLibrary("drm", .{});
        inline for (.{ "libseat", "libinput", "libudev" }) |lib| module.linkSystemLibrary(lib, .{});
    }
    module.addObjectFile(objects.path(b, "librediwm-native.a"));
    const scene = support.cTranslation(b, target, module.optimize.?, b.path("src/native/protocols.h"), &.{ "wayland-server", "pixman-1" });
    scene.addIncludePath(objects);
    module.addImport("native_scene", b.createModule(.{ .root_source_file = scene.getOutput() }));
    module.addImport("native_seat", support.cHeader(b, target, module.optimize.?, b.path("src/native/seat_internal.h"), &.{ "wayland-client", "wayland-server", "pixman-1" }));
    module.addImport("c_native", support.cHeader(b, module.resolved_target.?, module.optimize.?, b.path("src/native/desktop.h"), &.{}));
    support.addWallpaperCodec(b, module);
    support.addVolumes(b, module);
    inline for (.{ "wayland-server", "wayland-client", "pixman-1", "librsvg-2.0", "cairo", "freetype2", "harfbuzz", "fontconfig", "xkbcommon", "m" }) |lib| module.linkSystemLibrary(lib, .{});
    if (auth) addLockTest(b, module, use_llvm);
    b.installArtifact(b.addExecutable(.{
        .name = "rediwm-native-desktop",
        .root_module = module,
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    }));
}

fn addLockTest(b: *std.Build, module: *std.Build.Module, use_llvm: bool) void {
    const fixture = b.addExecutable(.{
        .name = "native-lock-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/native_lock_fixture.zig"),
            .target = module.resolved_target.?,
            .optimize = module.optimize.?,
            .link_libc = true,
        }),
        .use_llvm = use_llvm,
        .use_lld = use_llvm,
    });
    fixture.root_module.addImport("desktop", module);
    fixture.root_module.addCSourceFile(.{
        .file = b.path("tests/auth_test.c"),
        .flags = &.{ "-std=c11", "-UNDEBUG", "-DREDIWM_AUTH_EXTERNAL_WORKER", "-DREDIWM_AUTH_EMBEDDED_TEST" },
    });
    const run = b.addSystemCommand(&.{"python3"});
    run.addFileArg(b.path("tests/native_scene/outer.py"));
    run.addArgs(&.{ "zig-out/native-scene", "--auth", "--desktop" });
    run.addArtifactArg(fixture);
    b.step("test-native-auth", "Exercise native lock recovery with link-time fake PAM").dependOn(&run.step);
}
