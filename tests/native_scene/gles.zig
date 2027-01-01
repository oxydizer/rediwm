// Runs the GLES renderer on a fake EGL and GL driver. Every call and its
// arguments enter the trace, drivers fail at random, and nothing may outlive
// the context. The expected hash was recorded from gles.c at 49a3a2cd.
const std = @import("std");
const c = @import("native_scene");
const trace = @import("trace.zig");
const expect = std.testing.expect;
const Server = c.struct_server;
const Box = c.struct_rediwm_snap;
const Image = c.pixman_image_t;
// Original 49a3a2cd C trace with its original shader inputs: 794632515863214163.
// Re-recorded independently from that same C implementation with only the
// integrated shared YUV shader sources/SPIR-V and program headers replaced.
// Unchanged 1e9e7cf2 Zig renderer with those inputs emits the same trace.
// See docs/plans/native-qualification.md (integrated shader replay).
const recorded: u64 = 11152961320864732428;

const calls = trace.Log(enum { session, started, gl, egl, shader, uniform, read, import, offer, publish, frame, render, materialize, failed, bad_format, hdr, pixels });
const log = calls.log;

var prng: std.Random.DefaultPrng = undefined;
fn below(limit: u32) u32 {
    return prng.random().uintLessThan(u32, limit);
}
fn chance(one_in: u32) bool {
    return below(one_in) == 0;
}

// A card row binds windows to scene leaves. This trace stages none, so the
// scene's side only has to link.
fn unused() callconv(.c) void {
    unreachable;
}
comptime {
    for (.{
        "glUniform3f",                 "glUniform4f",                   "output_pixels",
        "rediwm_buffer_create_bound",  "rediwm_buffer_damage",          "rediwm_buffer_set_alpha_multiplier",
        "rediwm_buffer_set_dest_size", "rediwm_buffer_set_filter",      "rediwm_buffer_set_image",
        "rediwm_buffer_set_opacity",   "rediwm_buffer_set_sector_rect", "rediwm_buffer_set_source",
        "rediwm_buffer_size",          "rediwm_node_raise_to_top",      "rediwm_node_set_enabled",
        "rediwm_node_set_position",    "rediwm_tree_create",
    }) |name| @export(&unused, .{ .name = name });
}

// Driver state.
var word: [8]u64 align(16) = undefined;
var trouble: u32 = 1000;
var pending_error: c.GLenum = 0;
var alive: std.EnumArray(enum { texture, framebuffer, program, shader, image, sync, context, surface, display }, i32) = .initFill(0);
var next_name: u32 = 1;
var current: ?*anyopaque = null;
var row_length: usize = 0;
var framebuffer: i32 = 0;
var strict_bgra = false;
var missing: u32 = 0;
var extensions: [*:0]const u8 = "";
var gl_extensions: [*:0]const u8 = "";
var gl_version: [*:0]const u8 = "";
var node_path: ?[*:0]const u8 = null;
var query_ready = false;
var query_active: u32 = 0;
var query_begins: u32 = 0;
var query_ends: u32 = 0;
var query_results: u32 = 0;
var query_deleted: u32 = 0;

fn call(name: []const u8, arguments: anytype) void {
    log(.gl, .{name.len});
    trace.mix(name, arguments);
    if (chance(trouble)) pending_error = 0x0505;
}
const I = i32;
const F = f32;
fn void1(comptime name: []const u8, comptime A: type) void {
    @export(&struct {
        fn f(a: A) callconv(.c) void {
            call(name, .{a});
        }
    }.f, .{ .name = name });
}
fn void2(comptime name: []const u8, comptime A: type, comptime B: type) void {
    @export(&struct {
        fn f(a: A, b: B) callconv(.c) void {
            call(name, .{ a, b });
        }
    }.f, .{ .name = name });
}
fn void3(comptime name: []const u8, comptime A: type, comptime B: type, comptime C: type) void {
    @export(&struct {
        fn f(a: A, b: B, d: C) callconv(.c) void {
            call(name, .{ a, b, d });
        }
    }.f, .{ .name = name });
}
fn void4(comptime name: []const u8, comptime A: type) void {
    @export(&struct {
        fn f(a: A, b: A, d: A, e: A) callconv(.c) void {
            call(name, .{ a, b, d, e });
        }
    }.f, .{ .name = name });
}
comptime {
    for (.{ "glEnableVertexAttribArray", "glCompileShader", "glLinkProgram" }) |name| void1(name, I);
    for (.{ "glBlendFunc", "glAttachShader", "glDetachShader" }) |name| void2(name, I, I);
    void2("glUniform1i", I, I);
}
var filter_probe = false;
var linear_filters: u32 = 0;
var last_filter_min: I = 0;
var last_filter_mag: I = 0;
export fn glTexParameteri(target: I, pname: I, value: I) void {
    call("glTexParameteri", .{ target, pname, value });
    if (!filter_probe or target != c.GL_TEXTURE_2D) return;
    if (pname == c.GL_TEXTURE_MIN_FILTER) last_filter_min = value else if (pname == c.GL_TEXTURE_MAG_FILTER) last_filter_mag = value else return;
    if (value == c.GL_LINEAR) linear_filters += 1;
}
// Opt-in assertion of the actual shaped shader inputs, not fake pixels.
var shape_probe = false;
var shape_use: f32 = 0;
// Loose GL uniforms belong to the linked program, not the context. A
// program starts at zero and switching back preserves its cached value.
var shape_program: usize = 0;
var shape_use_by_program: [256]f32 = @splat(0);
export fn glUseProgram(program: I) void {
    call("glUseProgram", .{program});
    if (shape_probe) {
        shape_program = @intCast(program);
        shape_use = shape_use_by_program[shape_program];
    }
}
var shape_origin: [2]f32 = .{ 0, 0 };
var shape_size: [2]f32 = .{ 0, 0 };
var shape_radii: [4]f32 = @splat(0);
var shape_npoly: f32 = 0;
var shape_poly: [8]f32 = @splat(0);
var shape_sector_map: [2]f32 = @splat(0);
var shape_border: f32 = 0;
var shape_bcolor: [4]f32 = @splat(0);
var shape_sector_rect: [4]f32 = @splat(0);
var shape_sector_coords: [8]f32 = @splat(0);
const shape_location = struct {
    const use: I = 9101;
    const origin: I = 9102;
    const size: I = 9103;
    const radii: I = 9104;
    const npoly: I = 9105;
    const poly: I = 9106;
    const border: I = 9108;
    const bcolor: I = 9109;
    const sector_rect: I = 9110;
    const sector_coords: I = 9111;
    const sector_map: I = 9107;
};
export fn glUniform1f(location: I, value: F) void {
    call("glUniform1f", .{ location, value });
    if (shape_probe and location == shape_location.use) {
        shape_use = value;
        shape_use_by_program[shape_program] = value;
    }
    if (shape_probe and location == shape_location.border) shape_border = value;
    if (shape_probe and location == shape_location.npoly) shape_npoly = value;
}
export fn glUniform2f(location: I, x: F, y: F) void {
    call("glUniform2f", .{ location, x, y });
    if (shape_probe and location == shape_location.origin) shape_origin = .{ x, y };
    if (shape_probe and location == shape_location.size) shape_size = .{ x, y };
    if (shape_probe and location == shape_location.sector_map) shape_sector_map = .{ x, y };
}
// A small exact RGBA model only for the opt-in copy test. Legacy replay
// continues to mix the same calls and arguments as before.
var pixel_model = false;
var model_bound: usize = 0;
var model_source: usize = 0;
var reject_source_name: usize = 0;
const model_extent = 16 * 12;
var model_textures: [256][model_extent]u32 = @splat(@splat(0));
export fn glBindTexture(target: I, name: I) void {
    call("glBindTexture", .{ target, name });
    if (pixel_model) model_bound = @intCast(name);
}
var viewport_box: [4]I = @splat(0);
var scissor_box: [4]I = @splat(0);
var clear_clip: [4]I = @splat(0);
var draw_clip: [4]I = @splat(0);
var scissor_enabled = false;
// Only a blur's first step moves the viewport out of the picture.
var blur_draws: usize = 0;
export fn glViewport(x: I, y: I, w: I, h: I) void {
    if (x != 0 or y != 0) blur_draws += 1;
    viewport_box = .{ x, y, w, h };
    call("glViewport", .{ x, y, w, h });
}
export fn glScissor(x: I, y: I, w: I, h: I) void {
    scissor_box = .{ x, y, w, h };
    call("glScissor", .{ x, y, w, h });
}
export fn glEnable(value: I) void {
    if (value == c.GL_SCISSOR_TEST) scissor_enabled = true;
    call("glEnable", .{value});
}
export fn glDisable(value: I) void {
    if (value == c.GL_SCISSOR_TEST) scissor_enabled = false;
    call("glDisable", .{value});
}
export fn glColorMask(r: c.GLboolean, g: c.GLboolean, b: c.GLboolean, a: c.GLboolean) void {
    call("glColorMask", .{ r, g, b, a });
}
export fn glClear(mask: I) void {
    clear_clip = if (scissor_enabled) scissor_box else @splat(-1);
    call("glClear", .{mask});
}
var draw_calls: u64 = 0;
var clear_alpha: f32 = 1;
export fn glDrawArrays(mode: I, first: I, count: I) void {
    draw_calls += 1;
    draw_clip = if (scissor_enabled) scissor_box else @splat(-1);
    call("glDrawArrays", .{ mode, first, count });
}
export fn glClearColor(r: F, g: F, b: F, a: F) void {
    clear_alpha = a;
    call("glClearColor", .{ r, g, b, a });
}
export fn glFinish() void {
    call("glFinish", .{});
}
export fn glFlush() void {
    call("glFlush", .{});
}
export fn glBindFramebuffer(target: I, name: I) void {
    call("glBindFramebuffer", .{ target, name });
    framebuffer = name;
}
export fn glFramebufferTexture2D(target: I, attachment: I, kind: I, texture: I, level: I) void {
    call("glFramebufferTexture2D", .{ target, attachment, kind, texture, level });
    if (pixel_model) model_source = @intCast(texture);
}
export fn glVertexAttribPointer(index: I, size: I, kind: I, normalized: u8, stride: I, pointer: [*]const F) void {
    call("glVertexAttribPointer", .{ index, size, kind, normalized, stride });
    for (pointer[0..8]) |value| trace.mix("vertex", .{value});
}
export fn glTexImage2D(target: I, level: I, internal: I, width: I, height: I, border: I, format: I, kind: I, pixels: ?[*]const u32) void {
    call("glTexImage2D", .{ target, level, internal, width, height, border, format, kind, pixels != null });
    if (pixels) |words| {
        mixPixels(words[0..@intCast(width * height)]);
        if (pixel_model and width * height == model_extent) @memcpy(&model_textures[model_bound], words[0..model_extent]);
    }
}
export fn glCopyTexSubImage2D(target: I, level: I, x: I, y: I, src_x: I, src_y: I, width: I, height: I) void {
    call("glCopyTexSubImage2D", .{ target, level, x, y, src_x, src_y, width, height });
    if (pixel_model) {
        std.debug.assert(width * height == model_extent and model_source != model_bound);
        model_textures[model_bound] = model_textures[model_source];
    }
}
export fn glTexSubImage2D(target: I, level: I, x: I, y: I, width: I, height: I, format: I, kind: I, pixels: [*]const u32) void {
    call("glTexSubImage2D", .{ target, level, x, y, width, height, format, kind });
    mixPixels(pixels[0..@intCast(width * height)]);
    if (pixel_model) {
        const row_width: usize = @intCast(width);
        for (0..@intCast(height)) |row| {
            const dst = (@as(usize, @intCast(y)) + row) * 16 + @as(usize, @intCast(x));
            @memcpy(model_textures[model_bound][dst..][0..row_width], pixels[row * row_width ..][0..row_width]);
        }
    }
}
export fn glUniform2fv(location: I, count: I, values: [*]const F) void {
    log(.uniform, .{ location, count });
    for (values[0..@intCast(2 * count)]) |value| trace.mix("value", .{value});
    if (shape_probe and location == shape_location.poly and count == 4) shape_poly = values[0..8].*;
}
export fn glUniform4fv(location: I, count: I, values: [*]const F) void {
    log(.uniform, .{ location, count });
    for (values[0..@intCast(4 * count)]) |value| trace.mix("value", .{value});
    if (shape_probe and location == shape_location.bcolor and count == 1) shape_bcolor = values[0..4].*;
    if (shape_probe and location == shape_location.sector_rect and count == 1) shape_sector_rect = values[0..4].*;
    if (shape_probe and location == shape_location.sector_coords and count == 2) shape_sector_coords = values[0..8].*;
    if (shape_probe and location == shape_location.radii and count == 1) shape_radii = values[0..4].*;
}
export fn glUniformMatrix3fv(location: I, count: I, transpose: u8, values: [*]const F) void {
    log(.uniform, .{ location, count, transpose });
    for (values[0..9]) |value| trace.mix("value", .{value});
}
export fn glPixelStorei(name: I, value: I) void {
    call("glPixelStorei", .{ name, value });
    row_length = @intCast(value);
}
export fn glReadPixels(x: I, y: I, width: I, height: I, format: I, kind: I, pixels: [*]u32) void {
    log(.read, .{ x, y, width, height, format, kind });
    if (pixel_model and width * height == model_extent) {
        for (model_textures[model_source], pixels[0..model_extent]) |argb, *dst| {
            dst.* = argb & 0xff00ff00 | (argb & 0xff) << 16 | (argb >> 16 & 0xff);
        }
        return;
    }
    if (format == c.GL_BGRA_EXT and strict_bgra) {
        log(.bad_format, .{});
        pending_error = if (chance(2)) c.GL_INVALID_OPERATION else c.GL_INVALID_ENUM;
        return;
    }
    if (chance(trouble)) pending_error = 0x0505;
    const stride = if (row_length != 0) row_length else @as(usize, @intCast(width));
    for (0..@intCast(height)) |row| for (0..@intCast(width)) |column| {
        pixels[row * stride + column] = @truncate((row + 1) * 0x9e3779b1 +% (column + 1) * 0x85ebca77 +% next_name);
    };
}
export fn glGetError() c.GLenum {
    defer pending_error = 0;
    return pending_error;
}
export fn glCheckFramebufferStatus(target: I) c.GLenum {
    call("glCheckFramebufferStatus", .{target});
    if (pixel_model and reject_source_name != 0 and model_source == reject_source_name) return 0x8cd6;
    return if (chance(trouble)) 0x8cd6 else c.GL_FRAMEBUFFER_COMPLETE;
}
export fn glGetIntegerv(name: I, value: *I) void {
    call("glGetIntegerv", .{name});
    value.* = if (name == c.GL_GPU_DISJOINT_EXT) 0 else framebuffer;
}
export fn glGetString(name: c.GLenum) ?[*:0]const u8 {
    return switch (name) {
        c.GL_RENDERER => "fixture",
        c.GL_VERSION => gl_version,
        else => gl_extensions,
    };
}
fn generate(kind: anytype, count: I, names: [*]u32) void {
    log(.gl, .{count});
    for (names[0..@intCast(count)]) |*name| {
        name.* = next_name;
        next_name += 1;
        alive.getPtr(kind).* += 1;
    }
}
fn delete(kind: anytype, count: I, names: [*]const u32) void {
    log(.gl, .{ count, names[0] });
    for (names[0..@intCast(count)]) |name| alive.getPtr(kind).* -= @intFromBool(name != 0);
}
export fn glGenTextures(count: I, names: [*]u32) void {
    generate(.texture, count, names);
}
export fn glDeleteTextures(count: I, names: [*]const u32) void {
    delete(.texture, count, names);
}
export fn glGenFramebuffers(count: I, names: [*]u32) void {
    generate(.framebuffer, count, names);
}
export fn glDeleteFramebuffers(count: I, names: [*]const u32) void {
    delete(.framebuffer, count, names);
}
export fn glCreateShader(kind: I) u32 {
    log(.shader, .{kind});
    var name: [1]u32 = .{0};
    if (!chance(trouble)) generate(.shader, 1, &name);
    return name[0];
}
export fn glDeleteShader(name: u32) void {
    delete(.shader, 1, &.{name});
}
export fn glCreateProgram() u32 {
    var name: [1]u32 = undefined;
    generate(.program, 1, &name);
    if (shape_probe) shape_use_by_program[name[0]] = 0;
    return name[0];
}
export fn glDeleteProgram(name: u32) void {
    delete(.program, 1, &.{name});
}
export fn glShaderSource(name: u32, count: I, strings: [*]const [*:0]const u8, lengths: ?*const I) void {
    log(.shader, .{ name, count, lengths != null });
    for (strings[0..@intCast(count)]) |text| trace.mix(std.mem.span(text), .{});
}
export fn glGetShaderiv(name: u32, property: I, value: *I) void {
    log(.shader, .{ name, property });
    value.* = @intFromBool(!chance(trouble));
}
export fn glGetProgramiv(name: u32, property: I, value: *I) void {
    log(.shader, .{ name, property });
    value.* = @intFromBool(!chance(trouble));
}
export fn glGetShaderInfoLog(_: u32, size: I, _: ?*I, text: [*]u8) void {
    log(.shader, .{size});
    text[0..5].* = "fake\x00".*;
}
export fn glBindAttribLocation(program: u32, index: u32, name: [*:0]const u8) void {
    log(.shader, .{ program, index });
    trace.mix(std.mem.span(name), .{});
}
export fn glGetUniformLocation(program: u32, name: [*:0]const u8) I {
    const text = std.mem.span(name);
    log(.uniform, .{program});
    trace.mix(text, .{});
    if (shape_probe) {
        if (std.mem.eql(u8, text, "use_shape")) return shape_location.use;
        if (std.mem.eql(u8, text, "origin")) return shape_location.origin;
        if (std.mem.eql(u8, text, "size")) return shape_location.size;
        if (std.mem.eql(u8, text, "radii")) return shape_location.radii;
        if (std.mem.eql(u8, text, "npoly")) return shape_location.npoly;
        if (std.mem.eql(u8, text, "poly[0]")) return shape_location.poly;
        if (std.mem.eql(u8, text, "border")) return shape_location.border;
        if (std.mem.eql(u8, text, "bcolor")) return shape_location.bcolor;
        if (std.mem.eql(u8, text, "sector_rect")) return shape_location.sector_rect;
        if (std.mem.eql(u8, text, "sector_coords[0]")) return shape_location.sector_coords;
        if (std.mem.eql(u8, text, "sector_map")) return shape_location.sector_map;
    }
    return if (text.len % 5 == 4) -1 else @intCast(std.hash.Crc32.hash(text) % 5000);
}

fn egl(name: []const u8, arguments: anytype) c.EGLBoolean {
    log(.egl, .{name.len});
    trace.mix(name, arguments);
    return @intFromBool(!chance(trouble));
}
fn attributes(list: [*]const c.EGLint) void {
    var i: usize = 0;
    while (list[i] != c.EGL_NONE) : (i += 2) trace.mix("attribute", .{ list[i], list[i + 1] });
}
fn eglObject(kind: anytype, name: []const u8, slot: usize) ?*anyopaque {
    if (egl(name, .{}) == 0) return null;
    alive.getPtr(kind).* += 1;
    return @ptrCast(&word[slot]);
}
export fn eglGetPlatformDisplay(platform: c.EGLenum, device: ?*anyopaque, list: ?*const c.EGLAttrib) c.EGLDisplay {
    return if (egl("display", .{ platform, device != null, list != null }) != 0) @ptrCast(&word[0]) else null;
}
export fn eglInitialize(_: c.EGLDisplay, _: ?*c.EGLint, _: ?*c.EGLint) c.EGLBoolean {
    const ok = egl("eglInitialize", .{});
    alive.getPtr(.display).* += @intCast(ok);
    return ok;
}
export fn eglTerminate(_: c.EGLDisplay) c.EGLBoolean {
    alive.getPtr(.display).* -= 1;
    return egl("eglTerminate", .{});
}
export fn eglBindAPI(api: c.EGLenum) c.EGLBoolean {
    return egl("eglBindAPI", .{api});
}
export fn eglChooseConfig(_: c.EGLDisplay, list: [*]const c.EGLint, config: *c.EGLConfig, size: c.EGLint, count: *c.EGLint) c.EGLBoolean {
    attributes(list);
    config.* = @ptrCast(&word[1]);
    count.* = @intFromBool(!chance(trouble));
    return egl("eglChooseConfig", .{size});
}
export fn eglCreatePbufferSurface(_: c.EGLDisplay, _: c.EGLConfig, list: [*]const c.EGLint) c.EGLSurface {
    attributes(list);
    return eglObject(.surface, "eglCreatePbufferSurface", 2);
}
export fn eglCreateContext(_: c.EGLDisplay, _: c.EGLConfig, _: c.EGLContext, list: [*]const c.EGLint) c.EGLContext {
    attributes(list);
    return eglObject(.context, "eglCreateContext", 3);
}
export fn eglDestroySurface(_: c.EGLDisplay, _: c.EGLSurface) c.EGLBoolean {
    alive.getPtr(.surface).* -= 1;
    return egl("eglDestroySurface", .{});
}
export fn eglDestroyContext(_: c.EGLDisplay, _: c.EGLContext) c.EGLBoolean {
    alive.getPtr(.context).* -= 1;
    return egl("eglDestroyContext", .{});
}
export fn eglMakeCurrent(_: c.EGLDisplay, draw: c.EGLSurface, _: c.EGLSurface, context: c.EGLContext) c.EGLBoolean {
    const ok = egl("eglMakeCurrent", .{ draw != null, context != null });
    if (ok != 0 or context == null) current = context;
    return ok;
}
export fn eglGetCurrentContext() c.EGLContext {
    return current;
}
export fn eglGetError() c.EGLint {
    return @intCast(egl("eglGetError", .{}) + 0x3000);
}
export fn eglQueryString(_: c.EGLDisplay, name: c.EGLint) ?[*:0]const u8 {
    _ = egl("eglQueryString", .{name});
    return extensions;
}
var retired_fence_id: usize = 0;
var newest_retired_fence: c.EGLSync = null;
var retire_fence_error = false;
var retire_fence_create_fail = false;
export fn eglCreateSync(_: c.EGLDisplay, kind: c.EGLenum, list: ?*const c.EGLAttrib) c.EGLSync {
    if (pixel_model and kind == c.EGL_SYNC_FENCE) {
        if (retire_fence_create_fail) return null;
        retired_fence_id += 1;
        newest_retired_fence = @ptrFromInt(0x10000 + retired_fence_id * 16);
        alive.getPtr(.sync).* += 1;
        return newest_retired_fence;
    }
    trace.mix("sync", .{ kind, list != null });
    return eglObject(.sync, "eglCreateSync", 4);
}
export fn eglDestroySync(_: c.EGLDisplay, _: c.EGLSync) c.EGLBoolean {
    alive.getPtr(.sync).* -= 1;
    return egl("eglDestroySync", .{});
}
export fn eglClientWaitSync(_: c.EGLDisplay, sync: c.EGLSync, flags: c.EGLint, timeout: c.EGLTime) c.EGLint {
    std.debug.assert(flags == 0 and timeout == 0);
    if (retire_fence_error) return c.EGL_FALSE;
    return if (sync == newest_retired_fence) c.EGL_TIMEOUT_EXPIRED else c.EGL_CONDITION_SATISFIED;
}
const procedures = struct {
    pub fn eglQueryDevicesEXT(max: c.EGLint, devices: ?[*]c.EGLDeviceEXT, count: *c.EGLint) callconv(.c) c.EGLBoolean {
        const available: usize = 3;
        if (devices) |list| {
            for (list[0..available], 0..) |*device, i| device.* = @ptrCast(&word[5 + i]);
        }
        count.* = if (chance(20)) 0 else available;
        return egl("eglQueryDevicesEXT", .{max});
    }
    pub fn eglQueryDeviceStringEXT(device: c.EGLDeviceEXT, name: c.EGLint) callconv(.c) ?[*:0]const u8 {
        const index = (@intFromPtr(device) - @intFromPtr(&word)) / 8;
        _ = egl("eglQueryDeviceStringEXT", .{ index, name });
        return switch (index) {
            5 => null,
            6 => node_path,
            else => "/dev/zero",
        };
    }
    pub fn eglQueryDisplayAttribEXT(_: c.EGLDisplay, name: c.EGLint, value: *c.EGLAttrib) callconv(.c) c.EGLBoolean {
        value.* = if (chance(20)) 0 else @intCast(@intFromPtr(&word[6]));
        return egl("eglQueryDisplayAttribEXT", .{name});
    }
    pub fn eglQueryDmaBufModifiersEXT(_: c.EGLDisplay, format: c.EGLint, max: c.EGLint, modifiers: ?[*]u64, external: ?[*]c.EGLBoolean, count: *c.EGLint) callconv(.c) c.EGLBoolean {
        count.* = @divTrunc(format, 7) & 3;
        if (modifiers) |list| for (list[0..@intCast(max)], external.?, 0..) |*modifier, *special, i| {
            modifier.* = i * 0x1_0000_0001;
            special.* = @intFromBool(i == 1);
        };
        return egl("eglQueryDmaBufModifiersEXT", .{ format, max });
    }
    pub fn eglCreateImageKHR(_: c.EGLDisplay, context: c.EGLContext, target: c.EGLenum, buffer: c.EGLClientBuffer, list: [*]const c.EGLint) callconv(.c) c.EGLImageKHR {
        log(.import, .{ context != null, target, buffer != null });
        attributes(list);
        return eglObject(.image, "eglCreateImageKHR", 4);
    }
    pub fn eglDestroyImageKHR(_: c.EGLDisplay, _: c.EGLImageKHR) callconv(.c) c.EGLBoolean {
        alive.getPtr(.image).* -= 1;
        return egl("eglDestroyImageKHR", .{});
    }
    pub fn glEGLImageTargetTexture2DOES(target: c.GLenum, image: c.GLeglImageOES) callconv(.c) void {
        call("glEGLImageTargetTexture2DOES", .{ target, image != null });
    }
    pub fn eglDupNativeFenceFDANDROID(_: c.EGLDisplay, _: c.EGLSync) callconv(.c) c.EGLint {
        return if (egl("eglDupNativeFenceFDANDROID", .{}) != 0) std.c.dup(2) else -1;
    }
    pub fn glGenQueriesEXT(n: c.GLsizei, ids: [*c]c.GLuint) callconv(.c) void {
        for (0..@intCast(n)) |i| ids[i] = @intCast(i + 1);
    }
    pub fn glDeleteQueriesEXT(n: c.GLsizei, _: [*c]const c.GLuint) callconv(.c) void {
        query_deleted += @intCast(n);
    }
    pub fn glBeginQueryEXT(target: c.GLenum, id: c.GLuint) callconv(.c) void {
        std.debug.assert(target == c.GL_TIME_ELAPSED_EXT and query_active == 0 and id != 0);
        query_active = id;
        query_begins += 1;
    }
    pub fn glEndQueryEXT(target: c.GLenum) callconv(.c) void {
        std.debug.assert(target == c.GL_TIME_ELAPSED_EXT and query_active != 0);
        query_active = 0;
        query_ends += 1;
    }
    pub fn glGetQueryivEXT(target: c.GLenum, param: c.GLenum, value: [*c]c.GLint) callconv(.c) void {
        std.debug.assert(target == c.GL_TIME_ELAPSED_EXT and param == c.GL_QUERY_COUNTER_BITS_EXT);
        value.* = 64;
    }
    pub fn glGetQueryObjectuivEXT(id: c.GLuint, param: c.GLenum, value: [*c]c.GLuint) callconv(.c) void {
        std.debug.assert(id != 0 and param == c.GL_QUERY_RESULT_AVAILABLE_EXT);
        value.* = @intFromBool(query_ready);
    }
    pub fn glGetQueryObjectui64vEXT(id: c.GLuint, param: c.GLenum, value: [*c]c.GLuint64) callconv(.c) void {
        std.debug.assert(id != 0 and param == c.GL_QUERY_RESULT_EXT and query_ready);
        value.* = 450_000;
        query_results += 1;
    }
};
export fn eglGetProcAddress(raw: [*:0]const u8) ?*const anyopaque {
    const name = std.mem.span(raw);
    trace.mix(name, .{});
    inline for (@typeInfo(procedures).@"struct".decl_names, 1..) |known, bit| {
        if (std.mem.eql(u8, name, known)) return if (missing == bit) null else @ptrCast(&@field(procedures, known));
    }
    unreachable;
}

// The rest of the server.
extern fn gpu_enumerate(graphics: ?*c.struct_graphics, formats: ?*c.struct_dma_formats) ?[*:0]const u8;
export fn dma_start(_: *Server, graphics: ?*c.struct_graphics) ?*c.struct_dma_formats {
    const path = gpu_enumerate(graphics, @ptrCast(&word));
    log(.started, .{path != null});
    if (path) |node| trace.mix(std.mem.span(node), .{});
    return if (path == null) null else @ptrCast(&word);
}
export fn dma_finish(formats: ?*c.struct_dma_formats) void {
    log(.started, .{formats != null});
}
export fn dma_offer(_: ?*c.struct_dma_formats, format: u32, modifier: u64) bool {
    log(.offer, .{ format, modifier });
    return !chance(200);
}
var sampled_images: [32]*Image = undefined;
var sampled_count: usize = 0;
export fn dma_publish_sampled(server: *Server, target: c_int, fence: c_int, sampled: [*]const *Image, count: usize) bool {
    sampled_count = @min(count, sampled_images.len);
    @memcpy(sampled_images[0..sampled_count], sampled[0..sampled_count]);
    return dma_publish(server, target, fence);
}
export fn dma_hold_sampled(_: *Server, _: c_int, _: [*]const *Image, _: usize) bool {
    unreachable; // only a card row has private reads
}
export fn dma_publish(_: *Server, target: c_int, fence: c_int) bool {
    log(.publish, .{ target >= 0, fence >= 0 });
    if (fence >= 0) _ = std.c.close(fence);
    return fence >= 0;
}
export fn color_uniforms(view: *const c.struct_scene_view, color: [*]f32, white: f32) bool {
    trace.mix("color", .{white});
    color[0..4].* = .{ 1, 2, white, view.item.content.opacity };
    return view.primary != 0;
}
export fn draw_intersects(draw: *const c.struct_scene_draw, area: Box) bool {
    trace.mix("intersects", .{ draw.target.x, draw.target.y, area.x, area.width });
    return draw.target.x < area.x + area.width and draw.target.x + draw.target.width > area.x;
}
export fn full_frame(server: *const Server) Box {
    return .{ .width = c.pixman_image_get_width(server.output), .height = c.pixman_image_get_height(server.output) };
}

fn mixPixels(pixels: []const u32) void {
    trace.mix("pixels", .{@as(u32, @truncate(std.hash.Wyhash.hash(3, std.mem.sliceAsBytes(pixels))))});
}
fn mixImage(image: ?*Image) void {
    const size: usize = @intCast(c.pixman_image_get_stride(image) * c.pixman_image_get_height(image));
    log(.pixels, .{size});
    mixPixels(c.pixman_image_get_data(image)[0 .. size / 4]);
}

// Client images. The last ones came from a DMA-BUF.
const Client = struct { image: ?*Image = null, texture: c.struct_texture = .{} };
const Scene = struct {
    server: Server = .{},
    clients: [6]Client = @splat(.{}),
    buffers: [6]c.struct_rediwm_buffer = @splat(.{}),
    views: [6]c.struct_scene_view = @splat(.{}),
    draws: [6]c.struct_scene_draw = undefined,
    target: ?*c.struct_gpu_image = null,
    blurs: bool = false,

    fn importImage(self: *Scene, target: bool) ?*c.struct_gpu_image {
        const formats = [_]u32{ c.DRM_FORMAT_XRGB8888, c.DRM_FORMAT_ARGB8888, c.DRM_FORMAT_XRGB2101010 };
        const layout: c.struct_dma_layout = .{
            .width = 16,
            .height = 12,
            .format = formats[below(3)],
            .modifier = if (chance(4)) c.NATIVE_MOD_INVALID else @as(u64, below(3)) * 0x1_0000_0002,
            .planes = 1 + below(4),
            .fd = .{ 2, 1, 0, 2 },
            .offset = .{ 0, 5, 6, 7 },
            .stride = .{ 64, 65, 66, 67 },
        };
        return c.gpu_import(self.server.graphics, &layout, target);
    }

    fn replaceClient(self: *Scene, i: usize) void {
        const client = &self.clients[i];
        self.dropClient(i);
        client.image = c.pixman_image_create_bits(if (chance(2)) c.PIXMAN_a8r8g8b8 else c.PIXMAN_x8r8g8b8, @intCast(4 + below(5)), @intCast(3 + below(4)), null, 0);
        const count: usize = @intCast(c.pixman_image_get_width(client.image) * c.pixman_image_get_height(client.image));
        @memset(c.pixman_image_get_data(client.image)[0..count], @intCast(i * 0x01020304));
        if (i >= 4 and self.server.graphics != null and c.gpu_formats(self.server.graphics) != null) {
            const imported = self.importImage(false) orelse return;
            client.texture = .{ .buffer = @ptrCast(&word), .image = imported, .inverted = chance(2) };
            c.pixman_image_set_destroy_function(client.image, keep, &client.texture);
        }
    }
    fn dropClient(self: *Scene, i: usize) void {
        const client = &self.clients[i];
        if (client.image) |image| _ = c.pixman_image_unref(image);
        c.gpu_drop(client.texture.image);
        client.* = .{};
    }
    fn keep(_: ?*Image, _: ?*anyopaque) callconv(.c) void {}

    fn arrange(self: *Scene) void {
        const count = below(self.draws.len + 1);
        for (0..count) |i| {
            const client = below(self.clients.len);
            if (self.clients[client].image == null or chance(5)) self.replaceClient(client);
            const view = &self.views[i];
            self.buffers[i].image = self.clients[client].image;
            view.buffer = &self.buffers[i];
            view.primary = below(2);
            view.item.width = @intCast(1 + below(30));
            view.item.height = @intCast(1 + below(30));
            view.item.content.opacity = @as(f32, @floatFromInt(1 + below(4))) / 4;
            view.item.content.transform = if (chance(400)) 9 else below(8);
            view.item.content.src_box = .{ .x = @floatFromInt(below(3)), .y = 0.5, .width = 3, .height = @floatFromInt(1 + below(3)) };
            self.draws[i] = .{
                .view = view,
                .head = below(2),
                .source = .{ .x = @floatFromInt(below(3)), .y = 1, .width = 7.5, .height = 6, .dest_width = 5, .dest_height = 6 },
                .target = .{ .x = @intCast(below(40)), .y = @intCast(below(20)), .width = @intCast(1 + below(20)), .height = 9 },
            };
            if (self.blurs and chance(3)) self.draws[i].backdrop = .{ .sigma = @floatFromInt(1 + below(9)), .saturation = 1.6, .radius = 3 };
        }
        self.server.draws = .{ .data = &self.draws, .size = count * @sizeOf(c.struct_scene_draw), .alloc = @sizeOf(@TypeOf(self.draws)) };
        const width = c.pixman_image_get_width(self.server.output);
        const height = c.pixman_image_get_height(self.server.output);
        const x: i32 = @intCast(below(@intCast(width)));
        const y: i32 = @intCast(below(@intCast(height)));
        self.server.damage = if (chance(4)) full_frame(&self.server) else .{ .x = x, .y = y, .width = 1 + @as(i32, @intCast(below(@intCast(width - x)))), .height = 1 + @as(i32, @intCast(below(@intCast(height - y)))) };
    }

    fn step(self: *Scene) void {
        const server = &self.server;
        switch (below(12)) {
            0...4 => {
                self.arrange();
                const ok = c.gles_frame(server);
                log(.frame, .{ ok, server.damage.x, server.damage.y, server.damage.width, server.damage.height });
                if (!ok) log(.failed, .{});
                mixImage(server.output);
            },
            5...7 => {
                if (self.target == null and c.gpu_formats(server.graphics) != null) self.target = self.importImage(true);
                if (self.target == null) return;
                self.arrange();
                const hdr = chance(3);
                if (hdr) log(.hdr, .{});
                const head = below(2);
                log(.render, .{c.gpu_render(server, self.target, head, server.damage, if (hdr) 203 else 0)});
            },
            8 => {
                c.gpu_drop(self.target);
                self.target = null;
            },
            9 => {
                if (chance(4)) {
                    _ = c.pixman_image_unref(server.output);
                    server.output = newOutput();
                }
            },
            10 => self.replaceClient(below(self.clients.len)),
            else => if (self.clients[4 + below(2)].image) |image| {
                log(.materialize, .{c.gpu_materialize(image)});
                mixImage(image);
            },
        }
    }
};
fn newOutput() ?*Image {
    return c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, @intCast(20 + below(30)), @intCast(12 + below(20)), null, 0);
}

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern fn unsetenv(name: [*:0]const u8) c_int;
fn nextDescriptor() c_int {
    const fd = std.c.dup(2);
    _ = std.c.close(fd);
    return fd;
}

const all_extensions = "EGL_EXT_image_dma_buf_import EGL_EXT_image_dma_buf_import_modifiers EGL_ANDROID_native_fence_sync";
fn configure() void {
    const nodes = [_]?[*:0]const u8{ null, null, null, "", "/dev/null", "/dev/zero", "/missing", "/tmp" };
    const node = nodes[below(nodes.len)];
    _ = if (node) |path| setenv("REDIWM_RENDER_DRM_DEVICE", path, 1) else unsetenv("REDIWM_RENDER_DRM_DEVICE");
    trouble = ([_]u32{ 20, 1000, 20_000, 1_000_000_000 })[below(4)];
    missing = if (chance(5)) 1 + below(8) else 0;
    extensions = if (chance(8)) "EGL_KHR_none" else if (chance(4)) "EGL_EXT_image_dma_buf_import_modifiers" else all_extensions;
    gl_extensions = if (chance(3)) "GL_OES_none" else "GL_OES_none GL_EXT_read_format_bgra";
    gl_version = if (chance(3)) "OpenGL ES 2.0 fixture" else "OpenGL ES 3.2 fixture";
    strict_bgra = chance(4);
    node_path = if (chance(10)) "/tmp" else "/dev/null";
}

fn replay(blurs: bool) !void {
    trace.reset();
    prng = .init(541);
    const descriptor = nextDescriptor();
    for (0..250) |session| {
        configure();
        pending_error = 0;
        next_name = 1;
        var scene: Scene = .{ .blurs = blurs };
        const server = &scene.server;
        server.output = newOutput();
        for (server.heads[0..2], 0..) |*head, i| {
            head.index = @intCast(i);
            head.pixels = .{ .x = @intCast(i * 20), .y = @intCast(i * 3), .width = 24, .height = 18 };
        }
        server.graphics = c.gles_start(server);
        log(.session, .{ session, server.graphics != null, c.gpu_formats(server.graphics) != null });
        const steps: usize = if (server.graphics == null) 1 else 400;
        for (0..steps) |_| scene.step();
        for (0..scene.clients.len) |i| scene.dropClient(i);
        c.gpu_drop(scene.target);
        c.gles_finish(server.graphics);
        _ = c.pixman_image_unref(server.output);
        for (alive.values, 0..) |count, kind| if (count != 0) {
            std.debug.print("session {d}: {d} leaked objects of kind {d}\n", .{ session, count, kind });
            return error.LeakedObject;
        };
        try expect(current == null and row_length == 0 and nextDescriptor() == descriptor);
    }
}

test "the GLES renderer drives its driver like the recording" {
    try replay(false);
    try calls.expectComplete();
    try std.testing.expectEqual(recorded, trace.hash);
}

// The driver fails at random here too: a blur that cannot be made leaves the
// frame without one, and leaves nothing behind.
test "blurs release everything when the driver fails" {
    try replay(true);
    try std.testing.expect(blur_draws > 1000);
}

test "window-only GPU target clears transparent and avoids readback or background" {
    trace.reset();
    shape_probe = true;
    defer shape_probe = false;
    shape_use = 0;
    shape_origin = .{ 0, 0 };
    shape_size = .{ 0, 0 };
    shape_radii = @splat(0);
    prng = .init(623);
    trouble = 1_000_000_000;
    missing = 0;
    pending_error = 0;
    next_name = 1;
    strict_bgra = false;
    extensions = all_extensions;
    gl_extensions = "GL_EXT_read_format_bgra";
    gl_version = "OpenGL ES 3.2 fixture";
    node_path = "/dev/null";
    _ = unsetenv("REDIWM_RENDER_DRM_DEVICE");
    var server: Server = .{};
    for (0..10) |_| {
        server.graphics = c.gles_start(&server);
        if (server.graphics != null and c.gpu_formats(server.graphics) != null) break;
        c.gles_finish(server.graphics);
        server.graphics = null;
    }
    try expect(server.graphics != null);
    defer c.gles_finish(server.graphics);
    const layout: c.struct_dma_layout = .{
        .width = 16,
        .height = 12,
        .format = c.DRM_FORMAT_ARGB8888,
        .modifier = 0,
        .planes = 1,
        .fd = .{ 2, -1, -1, -1 },
        .stride = .{ 64, 0, 0, 0 },
    };
    const destination = c.gpu_import(server.graphics, &layout, true) orelse return error.ImportFailed;
    defer c.gpu_drop(destination);
    var window: c.struct_surface = .{};
    window.root = &window;
    var other: c.struct_surface = .{};
    other.root = &other;
    var buffer: c.struct_rediwm_buffer = .{ .image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 16, 12, null, 0) };
    defer _ = c.pixman_image_unref(buffer.image);
    @memset(c.pixman_image_get_data(buffer.image)[0..192], 0x80800000);
    var selected: c.struct_scene_view = .{ .surface = &window, .buffer = &buffer, .box = .{ .x = 100, .y = 110, .width = 16, .height = 12 } };
    selected.item.width = 16;
    selected.item.height = 12;
    selected.item.content.src_box = .{ .width = 16, .height = 12 };
    selected.item.content.opacity = 1;
    // Both the lifted window and the hidden view have their own imported
    // client buffer. Neither is represented by the regular culled list.
    const selected_import = c.gpu_import(server.graphics, &layout, false) orelse return error.ImportFailed;
    defer c.gpu_drop(selected_import);
    var selected_texture: c.struct_texture = .{ .buffer = @ptrCast(&word), .image = selected_import };
    c.pixman_image_set_destroy_function(buffer.image, Scene.keep, &selected_texture);
    const background_import = c.gpu_import(server.graphics, &layout, false) orelse return error.ImportFailed;
    defer c.gpu_drop(background_import);
    var hidden: c.struct_rediwm_buffer = .{ .image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 16, 12, null, 0) };
    defer _ = c.pixman_image_unref(hidden.image);
    var hidden_texture: c.struct_texture = .{ .buffer = @ptrCast(&word), .image = background_import };
    c.pixman_image_set_destroy_function(hidden.image, Scene.keep, &hidden_texture);
    var background = selected;
    background.surface = &other;
    background.buffer = &hidden;
    c.wl_list_init(&server.stack);
    c.wl_list_insert(&server.stack, &background.link);
    c.wl_list_insert(&background.link, &selected.link);
    const before_draws = draw_calls;
    const before_reads = calls.count(.read);
    try expect(c.gles_window_overlay(&server, &window, destination, selected.box));
    try std.testing.expectEqual(@as(u64, 1), draw_calls - before_draws);
    try std.testing.expectEqual(before_reads, calls.count(.read));
    try std.testing.expectEqual(@as(f32, 0), clear_alpha);

    // Actual GPU overlay path maps the same logical clip into this local
    // framebuffer, and resets the shape flag on the next ordinary draw.
    const spec: c.struct_rediwm_clip_spec = .{ .width = 12, .height = 8, .radii = @splat(4) };
    const clip = c.rediwm_clip_resolve(.{ .scale = 1 }, 102, 112, &spec);
    selected.item.clip = &clip;
    try expect(c.gles_window_overlay(&server, &window, destination, selected.box));
    try std.testing.expectEqual(@as(f32, 1), shape_use);
    try std.testing.expectEqualDeep([2]f32{ 2, 2 }, shape_origin);
    try std.testing.expectEqualDeep([2]f32{ 12, 8 }, shape_size);
    try std.testing.expectEqualDeep([4]f32{ 4, 4, 4, 4 }, shape_radii);
    selected.item.clip = null;
    try expect(c.gles_window_overlay(&server, &window, destination, selected.box));
    try std.testing.expectEqual(@as(f32, 0), shape_use);

    // Reuse a larger backing at the same origin. Both clear and rendering
    // must be clipped to the committed size, not the allocation extent.
    var larger = layout;
    larger.width = 32;
    larger.height = 24;
    larger.stride[0] = 128;
    const capacity = c.gpu_import(server.graphics, &larger, true) orelse return error.ImportFailed;
    defer c.gpu_drop(capacity);
    const before_capacity = draw_calls;
    try expect(c.gles_window_overlay_live(&server, &window, capacity, selected.box));
    try std.testing.expectEqual(@as(usize, 1), sampled_count);
    try std.testing.expect(sampled_images[0] == buffer.image);
    try std.testing.expectEqual(@as(u64, 1), draw_calls - before_capacity);
    try std.testing.expectEqualDeep([4]I{ 0, 0, 16, 12 }, viewport_box);
    try std.testing.expectEqualDeep(viewport_box, clear_clip);
    try std.testing.expectEqualDeep(viewport_box, draw_clip);
    try expect(!scissor_enabled);
    var smaller = selected.box;
    smaller.width = 13;
    smaller.height = 9;
    try expect(c.gles_window_overlay_live(&server, &window, capacity, smaller));
    try std.testing.expectEqualDeep([4]I{ 0, 0, 13, 9 }, viewport_box);
    try std.testing.expectEqualDeep(viewport_box, clear_clip);
    try std.testing.expectEqualDeep(viewport_box, draw_clip);
    try expect(!scissor_enabled);
    // Fixed-size plane: clear the entire backing, then constrain writes to
    // current content; shrinking must not expose stale pixels from this BO.
    for ([_]Box{ selected.box, smaller }) |box| {
        try expect(c.gles_window_overlay_padded(&server, &window, capacity, box, false));
        try std.testing.expectEqualDeep([4]I{ -1, -1, -1, -1 }, clear_clip);
        try std.testing.expectEqualDeep([4]I{ 0, 0, box.width, box.height }, viewport_box);
        try std.testing.expectEqualDeep(viewport_box, draw_clip);
        try std.testing.expectEqual(@as(f32, 0), clear_alpha);
        try std.testing.expectEqual(@as(usize, 1), sampled_count);
        try expect(sampled_images[0] == buffer.image and !scissor_enabled);
    }
    // The explicit modifier experiment clears the entire capacity on shrink,
    // but still restricts actual window draws to the unchanged logical crop.
    try expect(c.gles_window_overlay_zero_padding(&server, &window, capacity, smaller, false));
    try std.testing.expectEqualDeep([4]I{ 0, 0, 13, 9 }, viewport_box);
    try std.testing.expectEqualDeep([4]I{ -1, -1, -1, -1 }, clear_clip);
    try std.testing.expectEqualDeep(viewport_box, draw_clip);
    try std.testing.expectEqual(@as(f32, 0), clear_alpha);
    try std.testing.expectEqual(@as(usize, 1), sampled_count);
    try std.testing.expect(sampled_images[0] == buffer.image);
    try expect(!scissor_enabled);
    var too_large = selected.box;
    too_large.width = 33;
    const before_reject = draw_calls;
    try expect(!c.gles_window_overlay_live(&server, &window, capacity, too_large));
    try std.testing.expectEqual(before_reject, draw_calls);
    try std.testing.expectEqual(before_reads, calls.count(.read));

    // The lower view is completely hidden by the selected view in the
    // regular scene. An empty/cull-filtered draws array cannot restore it.
    // The live background pass must paint that view from the original stack.
    server.heads[0].mode.scale = c.SCALE_UNIT;
    server.heads[0].box = selected.box;
    server.heads[0].pixels = selected.box;
    const background_draws = draw_calls;
    try expect(c.gles_overlay_background(&server, &window, destination, 0));
    try std.testing.expectEqual(@as(usize, 1), sampled_count);
    try std.testing.expect(sampled_images[0] == hidden.image);
    try std.testing.expectEqual(@as(u64, 1), draw_calls - background_draws);
    try std.testing.expectEqual(@as(f32, 1), clear_alpha);
    try std.testing.expectEqual(before_reads, calls.count(.read));
    try std.testing.expectEqual(@as(usize, 0), server.draws.size);

    // Partial background repair clears exactly the damaged rectangle while
    // drawing the original hidden lower view, not the lifted window.
    const partial: c.struct_rediwm_snap = .{ .x = 3, .y = 2, .width = 4, .height = 5 };
    const partial_draws = draw_calls;
    try expect(c.gles_overlay_background_area(&server, &window, destination, 0, partial));
    try std.testing.expectEqualDeep([4]I{ 0, 0, 16, 12 }, viewport_box);
    try std.testing.expectEqualDeep([4]I{ 3, 2, 4, 5 }, clear_clip);
    try std.testing.expectEqualDeep(clear_clip, draw_clip);
    try std.testing.expectEqual(@as(u64, 1), draw_calls - partial_draws);
    try std.testing.expectEqual(@as(usize, 1), sampled_count);
    try std.testing.expect(sampled_images[0] == hidden.image);
    try expect(!scissor_enabled);

    // Disabled and unsupported paths must not touch the query API.
    try expect(!c.gles_resize_timer_start(&server));
    gl_extensions = "GL_EXT_read_format_bgra GL_EXT_disjoint_timer_query";
    try expect(c.gles_resize_timer_start(&server));
    query_ready = false;
    query_begins = 0;
    query_ends = 0;
    query_results = 0;
    query_deleted = 0;
    // Saturate the ring. Rendering must continue without blocking or
    // retrieving a result before availability is true.
    for (0..40) |_| try expect(c.gles_window_overlay_live(&server, &window, capacity, selected.box));
    try std.testing.expectEqual(@as(u32, 32), query_begins);
    try std.testing.expectEqual(query_begins, query_ends);
    try std.testing.expectEqual(@as(u32, 0), query_results);
    query_ready = true;
    try expect(c.gles_overlay_background(&server, &window, destination, 0));
    try std.testing.expectEqual(@as(u32, 32), query_results);
    try std.testing.expectEqual(@as(u32, 33), query_begins);
    try expect(c.gpu_render(&server, destination, 0, .{ .width = 16, .height = 12 }, 0));
    try std.testing.expectEqual(@as(u32, 34), query_begins);
    try expect(c.gles_window_overlay(&server, &window, destination, selected.box));
    try std.testing.expectEqual(@as(u32, 35), query_begins);
    c.gles_resize_timer_stop(&server);
    try expect(c.gles_window_overlay_live(&server, &window, capacity, selected.box));
    try std.testing.expectEqual(@as(u32, 35), query_begins);

    // Proof reads only the selected target. A wrong extent is refused
    // before a GL read, and a correct extent reads exactly once.
    const proof_pixels = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 16, 12, null, 0);
    defer _ = c.pixman_image_unref(proof_pixels);
    const proof_reads = calls.count(.read);
    try expect(!c.gles_read_target(&server, capacity, proof_pixels));
    try std.testing.expectEqual(proof_reads, calls.count(.read));
    try expect(c.gles_read_target(&server, destination, proof_pixels));
    try std.testing.expectEqual(proof_reads + 1, calls.count(.read));
}

test "immutable GPU copy patches retained source without changing old pixels" {
    trace.reset();
    prng = .init(623);
    trouble = 1_000_000_000;
    pending_error = 0;
    next_name = 1;
    strict_bgra = false;
    missing = 0;
    extensions = all_extensions;
    gl_extensions = "GL_EXT_read_format_bgra";
    gl_version = "OpenGL ES 3.2 fixture";
    node_path = "/dev/null";
    _ = unsetenv("REDIWM_RENDER_DRM_DEVICE");
    _ = setenv("REDIWM_NATIVE_SHM_PARTIAL_UPLOAD", "1", 1);
    defer _ = unsetenv("REDIWM_NATIVE_SHM_PARTIAL_UPLOAD");
    _ = setenv("REDIWM_NATIVE_SHM_PARTIAL_PROOF", "1", 1);
    defer _ = unsetenv("REDIWM_NATIVE_SHM_PARTIAL_PROOF");
    pixel_model = true;
    defer pixel_model = false;
    var server: Server = .{};
    for (0..10) |_| {
        server.graphics = c.gles_start(&server);
        if (server.graphics != null and c.gpu_formats(server.graphics) != null) break;
        c.gles_finish(server.graphics);
        server.graphics = null;
    }
    try expect(server.graphics != null);
    defer c.gles_finish(server.graphics);
    const layout: c.struct_dma_layout = .{
        .width = 16,
        .height = 12,
        .format = c.DRM_FORMAT_ARGB8888,
        .modifier = 0,
        .planes = 1,
        .fd = .{ 2, -1, -1, -1 },
        .stride = .{ 64, 0, 0, 0 },
    };
    const destination = c.gpu_import(server.graphics, &layout, true) orelse return error.ImportFailed;
    defer c.gpu_drop(destination);
    var window: c.struct_surface = .{};
    window.root = &window;
    const old = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 16, 12, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(old);
    @memset(c.pixman_image_get_data(old)[0..model_extent], 0x80302010);
    var buffer: c.struct_rediwm_buffer = .{ .image = old };
    var selected: c.struct_scene_view = .{ .surface = &window, .buffer = &buffer, .box = .{ .width = 16, .height = 12 } };
    selected.item.width = 16;
    selected.item.height = 12;
    selected.item.content.src_box = .{ .width = 16, .height = 12 };
    selected.item.content.opacity = 1;
    c.wl_list_init(&server.stack);
    c.wl_list_insert(&server.stack, &selected.link);
    try expect(c.gles_window_overlay(&server, &window, destination, selected.box));
    const original: *c.struct_texture = @ptrCast(@alignCast(c.pixman_image_get_destroy_data(old).?));
    try expect(original.uploaded);
    const original_name = original.name;
    const new = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 16, 12, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(new);
    @memcpy(c.pixman_image_get_data(new)[0..model_extent], c.pixman_image_get_data(old)[0..model_extent]);
    for (4..6) |y| for (6..9) |x| {
        c.pixman_image_get_data(new)[y * 16 + x] = 0x70604020;
    };
    const pending = try std.heap.c_allocator.create(c.struct_texture);
    pending.* = .{ .upload_source = c.pixman_image_ref(old), .upload_patch = .{ .x = 6, .y = 4, .width = 3, .height = 2 } };
    c.pixman_image_set_destroy_function(new, Scene.keep, pending);
    buffer.image = new;
    try expect(c.gles_window_overlay(&server, &window, destination, selected.box));
    const result: *c.struct_texture = @ptrCast(@alignCast(c.pixman_image_get_destroy_data(new).?));
    try expect(result.partial_upload and result.partial_proof and !result.partial_proof_failed and result.uploaded);
    try expect(result.name != original_name and original.name == original_name and result.upload_source == null);
    try std.testing.expectEqual(@as(u64, 24), result.uploaded_bytes);
    try std.testing.expectEqual(@as(u64, model_extent * 4), result.gpu_copy_bytes);
    try std.testing.expectEqualSlices(u32, c.pixman_image_get_data(old)[0..model_extent], &model_textures[original_name]);
    try std.testing.expectEqualSlices(u32, c.pixman_image_get_data(new)[0..model_extent], &model_textures[result.name]);

    // Refuse the optional copy if the source is not framebuffer-complete.
    // Retain the older image independently and verify exact full fallback.
    const fallback = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 16, 12, null, 0) orelse return error.OutOfMemory;
    defer _ = c.pixman_image_unref(fallback);
    @memcpy(c.pixman_image_get_data(fallback)[0..model_extent], c.pixman_image_get_data(new)[0..model_extent]);
    c.pixman_image_get_data(fallback)[1] = 0x50302010;
    const second_pending = try std.heap.c_allocator.create(c.struct_texture);
    second_pending.* = .{ .upload_source = c.pixman_image_ref(new), .upload_patch = .{ .x = 1, .width = 1, .height = 1 } };
    c.pixman_image_set_destroy_function(fallback, Scene.keep, second_pending);
    buffer.image = fallback;
    reject_source_name = result.name;
    defer reject_source_name = 0;
    try expect(c.gles_window_overlay(&server, &window, destination, selected.box));
    const full: *c.struct_texture = @ptrCast(@alignCast(c.pixman_image_get_destroy_data(fallback).?));
    try expect(full.uploaded and !full.partial_upload and full.upload_source == null);
    try std.testing.expectEqual(@as(u64, model_extent * 4), full.uploaded_bytes);
    try std.testing.expectEqual(@as(u64, 0), full.gpu_copy_bytes);
    try std.testing.expectEqualSlices(u32, c.pixman_image_get_data(fallback)[0..model_extent], &model_textures[full.name]);
    try std.testing.expectEqualSlices(u32, c.pixman_image_get_data(new)[0..model_extent], &model_textures[result.name]);
}

fn pendingRetired(serial: u64, ancestors: [4]u64, deltas: [4]Box, pixels: [model_extent]u32) !*Image {
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, 16, 12, null, 0) orelse return error.OutOfMemory;
    @memcpy(c.pixman_image_get_data(image)[0..model_extent], &pixels);
    const pending = try std.heap.c_allocator.create(c.struct_texture);
    pending.* = .{
        .retire_pending = true,
        .retire_requested = true, // Model a comparable small successor.
        .retire_serial = serial,
        .retire_ancestors = ancestors,
        .retire_deltas = deltas,
        .retire_width = 16,
        .retire_height = 12,
        .retire_format = c.PIXMAN_a8r8g8b8,
    };
    c.pixman_image_set_destroy_function(image, Scene.keep, pending);
    return image;
}

fn textureOf(image: *Image) *c.struct_texture {
    return @ptrCast(@alignCast(c.pixman_image_get_destroy_data(image).?));
}

test "retired names require final reference and signaled fence, use exact dirty union" {
    trace.reset();
    prng = .init(623);
    trouble = 1_000_000_000;
    pending_error = 0;
    next_name = 1;
    strict_bgra = false;
    missing = 0;
    extensions = all_extensions;
    gl_extensions = "GL_EXT_read_format_bgra";
    gl_version = "OpenGL ES 3.2 fixture";
    node_path = "/dev/null";
    _ = unsetenv("REDIWM_RENDER_DRM_DEVICE");
    _ = setenv("REDIWM_NATIVE_SHM_RETIRED_UPLOAD", "1", 1);
    defer _ = unsetenv("REDIWM_NATIVE_SHM_RETIRED_UPLOAD");
    _ = setenv("REDIWM_NATIVE_SHM_PARTIAL_PROOF", "1", 1);
    defer _ = unsetenv("REDIWM_NATIVE_SHM_PARTIAL_PROOF");
    pixel_model = true;
    defer pixel_model = false;
    var server: Server = .{};
    for (0..10) |_| {
        server.graphics = c.gles_start(&server);
        if (server.graphics != null and c.gpu_formats(server.graphics) != null) break;
        c.gles_finish(server.graphics);
        server.graphics = null;
    }
    try expect(server.graphics != null);
    defer if (server.graphics != null) c.gles_finish(server.graphics);
    const layout: c.struct_dma_layout = .{
        .width = 16,
        .height = 12,
        .format = c.DRM_FORMAT_ARGB8888,
        .modifier = 0,
        .planes = 1,
        .fd = .{ 2, -1, -1, -1 },
        .stride = .{ 64, 0, 0, 0 },
    };
    const destination = c.gpu_import(server.graphics, &layout, true) orelse return error.ImportFailed;
    var window: c.struct_surface = .{};
    window.root = &window;
    const initial: [model_extent]u32 = @splat(0x80302010);
    const patch_a: Box = .{ .x = 5, .y = 4, .width = 2, .height = 2 };
    const patch_b: Box = .{ .x = 7, .y = 5, .width = 2, .height = 2 };
    var first = initial;
    first[4 * 16 + 5] = 0x70604010;
    var second = first;
    second[5 * 16 + 7] = 0x50504010;
    const blank: [4]Box = @splat(.{});
    const a = try pendingRetired(100, @splat(0), blank, initial);
    var buffer: c.struct_rediwm_buffer = .{ .image = a };
    var selected: c.struct_scene_view = .{ .surface = &window, .buffer = &buffer, .box = .{ .width = 16, .height = 12 } };
    selected.item.width = 16;
    selected.item.height = 12;
    selected.item.content.src_box = .{ .width = 16, .height = 12 };
    selected.item.content.opacity = 1;
    c.wl_list_init(&server.stack);
    c.wl_list_insert(&server.stack, &selected.link);
    try expect(c.gles_window_overlay(&server, &window, destination, selected.box));
    const a_name = textureOf(a).name;
    const old_epoch = textureOf(a).retire_context_epoch;
    try expect(old_epoch != 0);
    // The older logical image remains live. No possible pool claim can
    // mutate it, even when its exact serial appears in the new journal.
    const b = try pendingRetired(101, .{ 100, 0, 0, 0 }, .{ patch_a, .{}, .{}, .{} }, first);
    buffer.image = b;
    try expect(c.gles_window_overlay(&server, &window, destination, selected.box));
    const b_name = textureOf(b).name;
    try expect(b_name != a_name and !textureOf(b).partial_upload);
    try std.testing.expectEqualSlices(u32, &initial, &model_textures[a_name]);
    _ = c.pixman_image_unref(a);
    _ = c.pixman_image_unref(b);
    // Newest retired name (B) is busy. A is older and ready, so the exact
    // bounding union of P1 and P2 patches A, without touching B.
    const next = try pendingRetired(102, .{ 101, 100, 0, 0 }, .{ patch_b, patch_a, .{}, .{} }, second);
    buffer.image = next;
    try expect(c.gles_window_overlay(&server, &window, destination, selected.box));
    const reused = textureOf(next);
    try expect(reused.name == a_name and reused.partial_upload and reused.partial_proof and !reused.partial_proof_failed);
    try std.testing.expectEqual(@as(u64, 48), reused.uploaded_bytes);
    try std.testing.expectEqual(@as(u64, 0), reused.gpu_copy_bytes);
    try std.testing.expectEqualSlices(u32, &second, &model_textures[a_name]);
    try std.testing.expectEqualSlices(u32, &first, &model_textures[b_name]);
    _ = c.pixman_image_unref(next);
    // Fence failure is not completion. Fresh full upload after invalidation.
    retire_fence_error = true;
    const fallback = try pendingRetired(103, .{ 102, 101, 100, 0 }, .{ .{}, patch_b, patch_a, .{} }, second);
    buffer.image = fallback;
    try expect(c.gles_window_overlay(&server, &window, destination, selected.box));
    try expect(!textureOf(fallback).partial_upload);
    try std.testing.expectEqual(@as(u64, model_extent * 4), textureOf(fallback).uploaded_bytes);
    retire_fence_error = false;
    // Failed fence creation must destroy rather than enqueue the name.
    retire_fence_create_fail = true;
    const sync_count = alive.getPtr(.sync).*;
    _ = c.pixman_image_unref(fallback);
    try std.testing.expectEqual(sync_count, alive.getPtr(.sync).*);
    retire_fence_create_fail = false;
    // Revisions without ancestry cannot alias unrelated retired names.
    // Reclaim under pressure is bounded to eight outstanding names/fences.
    for (0..12) |i| {
        const unrelated = try pendingRetired(200 + i, @splat(0), blank, initial);
        buffer.image = unrelated;
        try expect(c.gles_window_overlay(&server, &window, destination, selected.box));
        try expect(!textureOf(unrelated).partial_upload);
        _ = c.pixman_image_unref(unrelated);
        try expect(alive.getPtr(.sync).* <= 8);
    }
    c.gpu_drop(destination);
    c.gles_finish(server.graphics);
    server.graphics = null;
    try std.testing.expectEqual(@as(i32, 0), alive.getPtr(.sync).*);
    try std.testing.expectEqual(@as(i32, 0), alive.getPtr(.texture).*);

    // Simulate an old CPU snapshot surviving context destruction. The
    // fake driver recycles the EGL handle; epoch, not pointer, is decisive.
    server = .{};
    for (0..10) |_| {
        server.graphics = c.gles_start(&server);
        if (server.graphics != null and c.gpu_formats(server.graphics) != null) break;
        c.gles_finish(server.graphics);
        server.graphics = null;
    }
    try expect(server.graphics != null);
    const target = c.gpu_import(server.graphics, &layout, true) orelse return error.ImportFailed;
    const stale = try pendingRetired(100, @splat(0), blank, initial);
    const stale_texture = textureOf(stale);
    stale_texture.retire_pending = false;
    stale_texture.retire_context_epoch = old_epoch;
    stale_texture.upload_context = current;
    stale_texture.name = 999;
    stale_texture.uploaded = true;
    buffer.image = stale;
    c.wl_list_init(&server.stack);
    c.wl_list_insert(&server.stack, &selected.link);
    try expect(c.gles_window_overlay(&server, &window, target, selected.box));
    try expect(textureOf(stale).name != 999 and textureOf(stale).retire_context_epoch != old_epoch and !textureOf(stale).partial_upload);
    _ = c.pixman_image_unref(stale);
    c.gpu_drop(target);
    c.gles_finish(server.graphics);
    server.graphics = null;
    try std.testing.expectEqual(@as(i32, 0), alive.getPtr(.sync).*);
    try std.testing.expectEqual(@as(i32, 0), alive.getPtr(.texture).*);
}

test "flat annular sector reaches native GLES POLY uniforms" {
    trace.reset();
    shape_probe = true;
    defer shape_probe = false;
    shape_npoly = 0;
    shape_poly = @splat(0);
    shape_sector_map = @splat(-1);
    prng = .init(955);
    trouble = 1_000_000_000;
    missing = 0;
    pending_error = 0;
    next_name = 1;
    strict_bgra = false;
    extensions = all_extensions;
    gl_extensions = "GL_EXT_read_format_bgra";
    gl_version = "OpenGL ES 3.2 fixture";
    node_path = "/dev/null";
    _ = unsetenv("REDIWM_RENDER_DRM_DEVICE");
    var server: Server = .{};
    server.graphics = c.gles_start(&server) orelse return error.NoGraphics;
    defer c.gles_finish(server.graphics);
    server.output = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 48, 48, null, 0).?;
    defer _ = c.pixman_image_unref(server.output);
    const box: Box = .{ .x = 4, .y = 5, .width = 40, .height = 40 };
    var buffer: c.struct_rediwm_buffer = .{ .image = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 40, 40, null, 0) };
    defer _ = c.pixman_image_unref(buffer.image);
    var view: c.struct_scene_view = .{ .buffer = &buffer, .box = box };
    view.item.width = 40;
    view.item.height = 40;
    try expect(server.polar_ready.?(&server, buffer.image));
    view.item.content.src_box = .{ .width = 40, .height = 40 };
    view.item.content.opacity = 1;
    var draw: c.struct_scene_draw = .{
        .view = &view,
        .target = box,
        .source = .{ .width = 40, .height = 40, .dest_width = 40, .dest_height = 40 },
        .frame_clip = .{ .box = box, .sector = .{
            .center = .{ 20, 20 },
            .radii = .{ 6, 17 },
            .axis = .{ 0, -1 },
            .half_angle = .{ 0.8, 0.6 },
        } },
    };
    server.draws = .{ .data = &draw, .size = @sizeOf(c.struct_scene_draw), .alloc = @sizeOf(c.struct_scene_draw) };
    server.damage = .{ .width = 48, .height = 48 };
    try expect(c.gles_frame(&server));
    try std.testing.expectEqual(@as(f32, -1), shape_npoly);
    try std.testing.expectEqualDeep([8]f32{ 20, 20, 6, 17, 0, -1, 0.8, 0.6 }, shape_poly);
    try std.testing.expectEqualDeep([2]f32{ 0, 1 }, shape_sector_map);
    try std.testing.expectEqualDeep([2]f32{ 4, 5 }, shape_origin);
    try std.testing.expectEqual(@as(f32, 1), shape_use);
    const sector_program = shape_program;
    const sector_clip = draw.frame_clip;
    // A cropped destination still needs the whole source in polar space.
    view.preview_layer = true;
    view.item.content.sector_rect = .{ 0.25, 0, 0.5, 1 };
    draw.source.x = 10;
    draw.source.width = 20;
    draw.frame_clip.sector_height = 22;
    draw.frame_clip.sector_border = 3;
    draw.frame_clip.sector_color = .{ 0.5, 0, 0, 0.5 };
    try expect(c.gles_frame(&server));
    try std.testing.expectEqualDeep([2]f32{ 22, 1 }, shape_sector_map);
    try std.testing.expectEqualDeep([8]f32{ 0, 0, 1, 0, 0, 1, 1, 1 }, shape_sector_coords);
    try std.testing.expectEqualDeep(view.item.content.sector_rect, shape_sector_rect);
    try std.testing.expectEqualDeep(draw.frame_clip.sector_color, shape_bcolor);
    try expect(shape_border == 3);
    view.preview_layer = false;
    draw.source.x = 0;
    draw.source.width = 40;
    draw.frame_clip = sector_clip;
    try expect(c.gles_frame(&server));
    try std.testing.expectEqualDeep([2]f32{ 0, 1 }, shape_sector_map);
    try std.testing.expectEqualDeep([4]f32{ 0, 0, 0, 0 }, shape_sector_rect);
    try expect(shape_border == 0);
    draw.frame_clip = .{};
    try expect(c.gles_frame(&server));
    try expect(shape_program != sector_program);
    try std.testing.expectEqual(@as(f32, 0), shape_use);
    // The original program can reuse its cached enabled uniform, even
    // though the intervening ordinary program correctly used zero.
    draw.frame_clip = sector_clip;
    try expect(c.gles_frame(&server));
    try std.testing.expectEqual(sector_program, shape_program);
    try std.testing.expectEqual(@as(f32, 1), shape_use);
}

test "resampled client GLES draw scopes bilinear and restores exact copy filter" {
    trace.reset();
    prng = .init(955);
    trouble = 1_000_000_000;
    missing = 0;
    pending_error = 0;
    next_name = 1;
    strict_bgra = false;
    extensions = all_extensions;
    gl_extensions = "GL_EXT_read_format_bgra";
    gl_version = "OpenGL ES 3.2 fixture";
    node_path = "/dev/null";
    _ = unsetenv("REDIWM_RENDER_DRM_DEVICE");
    var server: Server = .{};
    server.graphics = c.gles_start(&server) orelse return error.NoGraphics;
    defer c.gles_finish(server.graphics);
    filter_probe = true;
    defer filter_probe = false;
    linear_filters = 0;
    last_filter_min = 0;
    last_filter_mag = 0;
    server.output = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 160, 16, null, 0).?;
    defer _ = c.pixman_image_unref(server.output);
    var buffer: c.struct_rediwm_buffer = .{ .image = c.pixman_image_create_bits(c.PIXMAN_x8r8g8b8, 126, 10, null, 0) };
    defer _ = c.pixman_image_unref(buffer.image);
    var surface: c.struct_surface = .{};
    var view: c.struct_scene_view = .{ .buffer = &buffer, .surface = &surface };
    view.item.width = 101;
    view.item.height = 8;
    view.item.content.src_box = .{ .width = 126, .height = 10 };
    view.item.content.opacity = 1;
    view.item.content.filter_mode = c.REDIWM_FILTER_BILINEAR;
    var draw: c.struct_scene_draw = .{
        .view = &view,
        .target = .{ .x = 1, .width = 127, .height = 10 },
        .source = .{ .width = 101, .height = 8, .dest_width = 101, .dest_height = 8 },
    };
    server.draws = .{ .data = &draw, .size = @sizeOf(c.struct_scene_draw), .alloc = @sizeOf(c.struct_scene_draw) };
    server.damage = .{ .width = 160, .height = 16 };
    try expect(c.gles_frame(&server));
    try std.testing.expectEqual(@as(u32, 2), linear_filters);
    try std.testing.expectEqual(@as(I, c.GL_NEAREST), last_filter_min);
    try std.testing.expectEqual(@as(I, c.GL_NEAREST), last_filter_mag);
    // The same client/texture, now one-to-one, gets no new linear calls.
    draw.target.width = 126;
    try expect(c.gles_frame(&server));
    try std.testing.expectEqual(@as(u32, 2), linear_filters);
    // Shell artwork and other compositor-owned buffers are still nearest.
    draw.target.width = 127;
    view.surface = null;
    try expect(c.gles_frame(&server));
    try std.testing.expectEqual(@as(u32, 2), linear_filters);
}
