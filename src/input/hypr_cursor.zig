//! Hyprcursor images for shell cursors and wp_cursor_shape_v1.
//!
//! The Xcursor manager stays the companion for missing shapes, Xwayland and
//! clients that draw their own cursors. Decode and archive reads stay off the
//! pointer-motion path: an uncached shape shows the companion until an idle
//! callback finishes, and the result is applied only if the same theme, name
//! and scale are still current. A displayed wlroots buffer stays valid if the
//! cache later drops it.

const std = @import("std");
const wl = @import("wayland").server.wl;
const Input = @import("../Input.zig");
const Output = @import("../Output.zig");
const ImageBuffer = @import("../ImageBuffer.zig");
const cursor_theme = @import("../cursor_theme.zig");
const theme_mod = @import("../hyprcursor/theme.zig");
const raster = @import("../hyprcursor/raster.zig");
const gpa = @import("../main.zig").gpa;
const log = std.log.scoped(.hyprcursor);

const max_cache_bytes: usize = 48 << 20;
const max_id: usize = 128;

const CacheKey = struct {
    generation: u64,
    shape: u32,
    side: u32,
    scale_bits: u32,
};

const CachedFrame = struct {
    buffer: *ImageBuffer,
    delay_ms: u32,
    hot_x: i32,
    hot_y: i32,
};

const CacheEntry = struct {
    frames: []CachedFrame,
    bytes: usize,
};

const Pending = struct {
    generation: u64,
    shape: u32,
    frame: u32,
    scale: f32,
    name: [64]u8,
    name_len: usize,
};

pub const Runtime = struct {
    theme: ?*theme_mod.Theme = null,
    requested: [max_id]u8 = undefined,
    requested_len: usize = 0,
    failed: bool = false,
    generation: u64 = 0,
    scale: f32 = 1,
    frame: u32 = 0,
    frame_started_ms: i64 = 0,
    /// The wlroots image is one of our buffers. A hold or companion clears it.
    visible: bool = false,
    shape: ?u32 = null,
    timer: ?*wl.EventSource = null,
    idle: ?*wl.EventSource = null,
    pending: ?Pending = null,
    cache: ?std.AutoHashMap(CacheKey, CacheEntry) = null,
    cache_bytes: usize = 0,
    order: std.ArrayList(CacheKey) = .empty,
};

pub fn deinit(input: *Input) void {
    disarm(input);
    if (input.hypr.timer) |timer| timer.remove();
    input.hypr.timer = null;
    if (input.hypr.idle) |idle| idle.remove();
    input.hypr.idle = null;
    dropCache(input);
    input.hypr.order.deinit(gpa);
    if (input.hypr.theme) |loaded| {
        loaded.deinit();
        gpa.destroy(loaded);
    }
    input.hypr.theme = null;
}

pub fn requested(input: *const Input) []const u8 {
    return input.hypr.requested[0..input.hypr.requested_len];
}

pub fn has(input: *const Input, name: [*:0]const u8) bool {
    const loaded = input.hypr.theme orelse return false;
    return loaded.find(std.mem.span(name)) != null;
}

/// Picker: a failed load leaves the running theme alone.
/// Reload: a failed load shows the companion and keeps the requested id.
pub fn installId(input: *Input, id: []const u8, picker: bool, force: bool) bool {
    if (input.server.greeter_mode or id.len == 0) {
        clear(input);
        return true;
    }
    if (id.len >= max_id) return fail(input, id, picker, error.NameTooLong);
    const same = std.mem.eql(u8, id, requested(input));
    if (!force and same and !input.hypr.failed and input.hypr.theme != null) return true;

    const staged = prepareId(input, id, input.server.config.input.cursor_size) catch |err|
        return fail(input, id, picker, err);
    commitId(input, staged, id);
    return true;
}

/// A prepared Hyprcursor replacement: the loaded theme and the initial raster
/// at the requested cursor size, owned until `commitId` publishes it. Nothing
/// in `input` changes while it is held; a failed preparation frees itself.
pub const Staged = struct {
    theme: *theme_mod.Theme,
    shape: u32,
    frames: []raster.Frame,
    scale: f32,
    logical: u32,
};

/// Load a Hyprcursor id and raster its first frame without touching the
/// running theme, so a caller can refuse the switch after any failure.
pub fn prepareId(input: *Input, id: []const u8, logical: u32) !Staged {
    if (id.len >= max_id) return error.NameTooLong;
    const path = try cursor_theme.hyprcursorPath(gpa, input.server.io, id);
    const root = path orelse return error.NotFound;
    defer gpa.free(root);
    const loaded = try gpa.create(theme_mod.Theme);
    errdefer gpa.destroy(loaded);
    loaded.* = try theme_mod.load(gpa, input.server.io, root);
    errdefer loaded.deinit();
    const scale = outputScale(input);
    const prepared = try prepareTheme(loaded, logical, scale);
    return .{
        .theme = loaded,
        .shape = prepared.shape,
        .frames = prepared.frames,
        .scale = scale,
        .logical = logical,
    };
}

/// Publish a prepared replacement: swap the theme, cache the initial raster
/// and redisplay. Takes ownership of `staged`.
pub fn commitId(input: *Input, staged: Staged, id: []const u8) void {
    swapTheme(input, staged.theme, id, staged.scale);
    cacheFrames(input, staged.shape, staged.frames, staged.scale, staged.logical) catch |err| {
        log.warn("hyprcursor initial frame: {}", .{err});
    };
    log.info("Loaded Hyprcursor theme '{s}'", .{id});
    redisplay(input);
}

pub fn clear(input: *Input) void {
    disarm(input);
    dropCache(input);
    if (input.hypr.theme) |loaded| {
        loaded.deinit();
        gpa.destroy(loaded);
    }
    input.hypr.theme = null;
    input.hypr.requested_len = 0;
    input.hypr.failed = false;
    input.hypr.shape = null;
    input.hypr.generation += 1;
}

/// True when this theme will draw `name` (now, or once the idle raster lands).
pub fn show(input: *Input, name: [*:0]const u8) bool {
    const loaded = input.hypr.theme orelse return false;
    const found = loaded.find(std.mem.span(name)) orelse return false;
    const index: u32 = @intCast(found);
    const scale = outputScale(input);
    const same = input.hypr.shape == index and input.hypr.scale == scale;
    input.hypr.shape = index;
    input.hypr.scale = scale;
    if (input.cursor_holds.count() != 0) return true;
    if (same and input.hypr.visible and input.hypr.pending == null) return true;
    if (!same) input.hypr.frame = 0;
    if (lookup(input, index, scale)) |entry| {
        present(input, entry, input.hypr.frame);
        return true;
    }
    disarm(input);
    showCompanion(input, name);
    schedule(input, std.mem.span(name), index, scale, input.hypr.frame);
    return true;
}

pub fn noteScale(input: *Input) void {
    if (input.hypr.theme == null) return;
    if (input.cursor_source != .default and input.cursor_source != .theme) return;
    const shape = input.hypr.shape orelse return;
    const scale = outputScale(input);
    if (scale == input.hypr.scale) return;
    input.hypr.scale = scale;
    const name = input.cursor_name orelse return;
    if (input.cursor_holds.count() != 0) return;
    if (lookup(input, shape, scale)) |entry| {
        present(input, entry, input.hypr.frame);
        return;
    }
    // The displayed raster is sized for the previous scale: stop its
    // animation and draw the companion, which has the correct size and
    // hotspot at the new scale, until the idle raster lands — the same
    // fallback show() uses for an uncached shape.
    disarm(input);
    log.info("hyprcursor scale {d}: drawing the companion until the raster lands", .{scale});
    showCompanion(input, name);
    schedule(input, std.mem.span(name), shape, scale, input.hypr.frame);
}

pub fn disarm(input: *Input) void {
    input.hypr.pending = null;
    input.hypr.visible = false;
    if (input.hypr.timer) |timer| timer.timerUpdate(0) catch {};
}

const Prepared = struct { shape: u32, frames: []raster.Frame };

// Cache the default when possible. Partial themes can still supply named
// cursors, so accept one as soon as any of its shapes renders successfully.
fn prepareTheme(loaded: *const theme_mod.Theme, logical: u32, scale: f32) !Prepared {
    const default = loaded.find("default");
    if (default) |index| {
        if (try prepareShape(loaded, index, logical, scale)) |prepared| return prepared;
    }
    for (loaded.shapes, 0..) |_, index| {
        if (default == index) continue;
        if (try prepareShape(loaded, index, logical, scale)) |prepared| return prepared;
    }
    return error.NoRenderableShapes;
}

fn prepareShape(loaded: *const theme_mod.Theme, index: usize, logical: u32, scale: f32) !?Prepared {
    const frames = raster.render(gpa, loaded.shapes[index], logical, scale) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    return .{ .shape = @intCast(index), .frames = frames };
}

fn swapTheme(input: *Input, loaded: *theme_mod.Theme, id: []const u8, scale: f32) void {
    disarm(input);
    dropCache(input);
    if (input.hypr.theme) |old| {
        old.deinit();
        gpa.destroy(old);
    }
    input.hypr.theme = loaded;
    input.hypr.generation += 1;
    input.hypr.failed = false;
    input.hypr.scale = scale;
    input.hypr.frame = 0;
    input.hypr.shape = null;
    input.hypr.requested_len = id.len;
    @memcpy(input.hypr.requested[0..id.len], id);
}

/// A refused id: a reload drops the native theme, keeps the requested id and
/// draws the companion; a picker only reports, leaving the running theme,
/// the requested id and the animation state untouched.
pub fn refuseId(input: *Input, id: []const u8, picker: bool, err: anyerror) void {
    if (picker) {
        log.warn("Hyprcursor theme '{s}' did not load ({s})", .{ id, @errorName(err) });
        return;
    }
    log.warn("Hyprcursor theme '{s}' did not load ({s}); using the Xcursor companion", .{ id, @errorName(err) });
    clear(input);
    if (id.len < max_id) {
        input.hypr.requested_len = id.len;
        @memcpy(input.hypr.requested[0..id.len], id);
    }
    input.hypr.failed = true;
}

fn fail(input: *Input, id: []const u8, picker: bool, err: anyerror) bool {
    refuseId(input, id, picker, err);
    if (picker) return false;
    redisplay(input);
    return true;
}

fn redisplay(input: *Input) void {
    if (input.cursor_holds.count() != 0) return;
    switch (input.cursor_source) {
        .default, .theme => if (input.cursor_name) |name| {
            if (!show(input, name)) showCompanion(input, name);
        },
        else => {},
    }
}

fn showCompanion(input: *Input, name: [*:0]const u8) void {
    const companion = if (input.cursor_mgr.getXcursor(name, 1) != null) name else "default";
    input.cursor.setXcursor(input.cursor_mgr, companion);
}

fn schedule(input: *Input, name: []const u8, shape: u32, scale: f32, frame: u32) void {
    var pending = Pending{
        .generation = input.hypr.generation,
        .shape = shape,
        .frame = frame,
        .scale = scale,
        .name = undefined,
        .name_len = @min(name.len, @as(usize, 64)),
    };
    @memcpy(pending.name[0..pending.name_len], name[0..pending.name_len]);
    input.hypr.pending = pending;
    if (input.hypr.idle != null) return;
    input.hypr.idle = input.server.wl_server.getEventLoop().addIdle(*Input, onIdle, input) catch null;
}

fn onIdle(input: *Input) void {
    input.hypr.idle = null;
    const pending = input.hypr.pending orelse return;
    input.hypr.pending = null;
    const loaded = input.hypr.theme orelse return;
    if (pending.generation != input.hypr.generation or pending.shape >= loaded.shapes.len) return;
    const frames = raster.render(gpa, loaded.shapes[pending.shape], input.server.config.input.cursor_size, pending.scale) catch |err| {
        log.warn("hyprcursor shape raster: {}", .{err});
        if (stillCurrent(input, pending)) {
            disarm(input);
            showCompanion(input, input.cursor_name.?);
        }
        return;
    };
    cacheFrames(input, pending.shape, frames, pending.scale, input.server.config.input.cursor_size) catch |err| {
        log.warn("hyprcursor shape cache: {}", .{err});
        return;
    };
    if (!stillCurrent(input, pending)) return;
    if (lookup(input, pending.shape, pending.scale)) |entry| present(input, entry, pending.frame);
}

fn stillCurrent(input: *const Input, pending: Pending) bool {
    if (pending.generation != input.hypr.generation) return false;
    if (input.cursor_holds.count() != 0) return false;
    if (input.cursor_source != .default and input.cursor_source != .theme) return false;
    if (input.hypr.shape != pending.shape or input.hypr.scale != pending.scale) return false;
    const name = input.cursor_name orelse return false;
    const shown = std.mem.span(name);
    return std.mem.eql(u8, shown, pending.name[0..pending.name_len]);
}

fn cacheFrames(input: *Input, shape: u32, frames: []raster.Frame, scale: f32, logical: u32) !void {
    defer gpa.free(frames);
    var next: usize = 0;
    errdefer for (frames[next..]) |frame| frame.deinit(gpa);
    const loaded = input.hypr.theme orelse return error.NoTheme;
    if (shape >= loaded.shapes.len or frames.len == 0) return error.BadImage;
    const request = raster.pixelSide(logical, scale, loaded.shapes[shape].nominal_size);
    const cached = try gpa.alloc(CachedFrame, frames.len);
    errdefer gpa.free(cached);
    var filled: usize = 0;
    errdefer for (cached[0..filled]) |frame| frame.buffer.base.drop();
    var bytes: usize = 0;
    for (frames) |frame| {
        if (frame.side == 0 or frame.pixels.len != @as(usize, frame.side) * frame.side) return error.BadImage;
        const image = ImageBuffer.createFromDecoded(.{
            .width = @intCast(frame.side),
            .height = @intCast(frame.side),
            .pixels = frame.pixels,
            .has_alpha = true,
        }) catch |err| {
            frame.deinit(gpa);
            next += 1;
            return err;
        };
        next += 1;
        cached[filled] = .{
            .buffer = image,
            .delay_ms = frame.delay_ms,
            .hot_x = raster.logicalHotspot(frame.hotspot_x, scale),
            .hot_y = raster.logicalHotspot(frame.hotspot_y, scale),
        };
        filled += 1;
        bytes += frame.pixels.len * @sizeOf(u32);
    }
    const key = keyFor(input, shape, @intCast(request), scale);
    if (input.hypr.cache == null) input.hypr.cache = std.AutoHashMap(CacheKey, CacheEntry).init(gpa);
    const cache = &input.hypr.cache.?;
    const entry = CacheEntry{ .frames = cached, .bytes = bytes };
    if (cache.getPtr(key)) |previous| {
        release(input, previous.*);
        previous.* = entry;
    } else {
        try input.hypr.order.ensureUnusedCapacity(gpa, 1);
        try cache.put(key, entry);
        input.hypr.order.appendAssumeCapacity(key);
    }
    input.hypr.cache_bytes += bytes;
    while (input.hypr.cache_bytes > max_cache_bytes and input.hypr.order.items.len > 1) {
        const old = input.hypr.order.orderedRemove(0);
        if (std.meta.eql(old, key)) {
            input.hypr.order.append(gpa, old) catch {};
            break;
        }
        if (cache.fetchRemove(old)) |removed| release(input, removed.value);
    }
}

fn keyFor(input: *const Input, shape: u32, side: i32, scale: f32) CacheKey {
    return .{
        .generation = input.hypr.generation,
        .shape = shape,
        .side = @intCast(side),
        .scale_bits = @bitCast(scale),
    };
}

fn lookup(input: *Input, shape: u32, scale: f32) ?CacheEntry {
    const loaded = input.hypr.theme orelse return null;
    if (shape >= loaded.shapes.len) return null;
    const side = raster.pixelSide(input.server.config.input.cursor_size, scale, loaded.shapes[shape].nominal_size);
    if (input.hypr.cache) |*cache| return cache.get(keyFor(input, shape, @intCast(side), scale));
    return null;
}

fn present(input: *Input, entry: CacheEntry, frame_index: u32) void {
    if (entry.frames.len == 0) return;
    const index = frame_index % @as(u32, @intCast(entry.frames.len));
    const frame = entry.frames[index];
    input.hypr.frame = index;
    input.hypr.visible = true;
    input.cursor.setBuffer(&frame.buffer.base, frame.hot_x, frame.hot_y, input.hypr.scale);
    const delay: u32 = if (entry.frames.len > 1) frame.delay_ms else 0;
    if (delay == 0) {
        if (input.hypr.timer) |timer| timer.timerUpdate(0) catch {};
        return;
    }
    const now = @import("platform").clock.monotonicMs();
    const elapsed: i64 = if (input.hypr.frame_started_ms == 0) 0 else now - input.hypr.frame_started_ms;
    const remain: u32 = if (elapsed <= 0 or elapsed >= delay) delay else @intCast(delay - @as(u32, @intCast(elapsed)));
    input.hypr.frame_started_ms = now - @as(i64, delay - remain);
    if (input.hypr.timer == null) {
        input.hypr.timer = input.server.wl_server.getEventLoop().addTimer(*Input, onTimer, input) catch return;
    }
    input.hypr.timer.?.timerUpdate(@intCast(@max(remain, 1))) catch {};
}

fn onTimer(input: *Input) c_int {
    const shape = input.hypr.shape orelse return 0;
    if (!input.hypr.visible) return 0;
    if (input.cursor_holds.count() != 0 or (input.cursor_source != .default and input.cursor_source != .theme)) return 0;
    const entry = lookup(input, shape, input.hypr.scale) orelse return 0;
    if (entry.frames.len < 2) return 0;
    input.hypr.frame_started_ms = 0;
    present(input, entry, input.hypr.frame + 1);
    return 0;
}

fn dropCache(input: *Input) void {
    if (input.hypr.cache) |*cache| {
        var entries = cache.iterator();
        while (entries.next()) |entry| release(input, entry.value_ptr.*);
        cache.deinit();
        input.hypr.cache = null;
    }
    input.hypr.order.clearRetainingCapacity();
    input.hypr.cache_bytes = 0;
}

fn release(input: *Input, entry: CacheEntry) void {
    input.hypr.cache_bytes -|= entry.bytes;
    for (entry.frames) |frame| frame.buffer.base.drop();
    gpa.free(entry.frames);
}

fn outputScale(input: *const Input) f32 {
    if (Output.atLayout(input.server, input.cursor.x, input.cursor.y)) |output| {
        if (output.wlr_output.scale > 0) return output.wlr_output.scale;
    }
    var iterator = input.server.outputs.iterator(.forward);
    if (iterator.next()) |output| if (output.wlr_output.scale > 0) return output.wlr_output.scale;
    return 1;
}
