// Context-owned, bounded retirement cache for immutable client textures.
// Only called by the final Pixman image destructor. A zero-timeout EGL
// fence poll must succeed before a name can be transferred to a new image.
const std = @import("std");
const c = @import("native_scene");
const rect = @import("native_damage_rect.zig");
const Texture = c.struct_texture;
const Box = c.struct_rediwm_snap;

const limit = 8;
const byte_limit = 16 * 1024 * 1024;
const Entry = struct {
    name: c.GLuint = 0,
    serial: u64 = 0,
    width: i32 = 0,
    height: i32 = 0,
    format: u32 = 0,
    fence: c.EGLSync = null,
    bytes: u64 = 0,
    age: u64 = 0,
};

pub const Claim = struct { name: c.GLuint, patch: Box };

const Pool = struct {
    display: c.EGLDisplay = null,
    context: c.EGLContext = null,
    epoch: u64 = 0,
    entries: [limit]Entry = @splat(.{}),
    bytes: u64 = 0,
    count: usize = 0,
    peak_bytes: u64 = 0,
    peak_count: usize = 0,
    age: u64 = 0,
    offers: u64 = 0,
    retired: u64 = 0,
    attempts: u64 = 0,
    claimed: u64 = 0,
    older: u64 = 0,
    busy: u64 = 0,
    invalid: u64 = 0,
    evictions: u64 = 0,
    patched: u64 = 0,
    patch_failed: u64 = 0,
    proof_failed: u64 = 0,
};

var pool: Pool = .{};
var next_epoch: u64 = 1;

pub fn start(display: c.EGLDisplay, context: c.EGLContext) void {
    if (next_epoch == 0) {
        pool = .{};
        return;
    }
    pool = .{ .display = display, .context = context, .epoch = next_epoch };
    next_epoch +%= 1;
}

fn current() bool {
    return pool.context != null and c.eglGetCurrentContext() == pool.context;
}

// EGL context handles may be recycled by a driver. Match the renderer
// epoch as well as the current handle before touching an old GL name.
pub fn contextEpoch() u64 {
    return if (current()) pool.epoch else 0;
}

pub fn owns(texture: *const Texture) bool {
    return texture.retire_context_epoch != 0 and texture.retire_context_epoch == pool.epoch and
        texture.upload_context == pool.context and current();
}

fn remove(entry: *Entry, delete: bool) void {
    if (entry.name == 0) return;
    pool.bytes -= entry.bytes;
    pool.count -= 1;
    if (current()) {
        _ = c.eglDestroySync(pool.display, entry.fence);
        if (delete) c.glDeleteTextures(1, &entry.name);
    }
    entry.* = .{};
}

fn evictOldest() void {
    var oldest: ?*Entry = null;
    for (&pool.entries) |*entry| {
        if (entry.name != 0 and (oldest == null or entry.age < oldest.?.age)) oldest = entry;
    }
    if (oldest) |entry| {
        remove(entry, true);
        pool.evictions += 1;
    }
}

// Called only from forget(), after the last image ref is released. Fence
// creation follows all earlier draws on this exact GL context. No flush
// or blocking wait: the next normal render submission dispatches it.
pub fn retire(texture: *Texture) bool {
    if (texture.retire_serial == 0 or !texture.retire_requested or texture.retire_pending or !texture.uploaded or
        texture.name == 0 or !owns(texture)) return false;
    pool.offers += 1;
    if (texture.retire_width <= 0 or texture.retire_height <= 0) return false;
    const bytes = @as(u64, @intCast(texture.retire_width)) * @as(u64, @intCast(texture.retire_height)) * 4;
    if (bytes > byte_limit) return false;
    const fence = c.eglCreateSync(pool.display, c.EGL_SYNC_FENCE, null) orelse {
        pool.invalid += 1;
        return false;
    };
    while (pool.count == limit or pool.bytes + bytes > byte_limit) evictOldest();
    for (&pool.entries) |*entry| {
        if (entry.name != 0) continue;
        pool.age +%= 1;
        entry.* = .{
            .name = texture.name,
            .serial = texture.retire_serial,
            .width = texture.retire_width,
            .height = texture.retire_height,
            .format = texture.retire_format,
            .fence = fence,
            .bytes = bytes,
            .age = pool.age,
        };
        pool.count += 1;
        pool.bytes += bytes;
        pool.peak_count = @max(pool.peak_count, pool.count);
        pool.peak_bytes = @max(pool.peak_bytes, pool.bytes);
        pool.retired += 1;
        return true;
    }
    unreachable;
}

// This only considers exact CPU ancestors from the bounded journal. Union
// every interposed change, even revisions that were never rendered.
pub fn claim(texture: *const Texture) ?Claim {
    if (!texture.retire_pending or texture.retire_width <= 0 or texture.retire_height <= 0 or !current()) return null;
    pool.attempts += 1;
    const force_older = if (std.c.getenv("REDIWM_NATIVE_SHM_RETIRED_FORCE_OLDER")) |value|
        std.mem.eql(u8, std.mem.span(value), "1")
    else
        false;
    var patch: Box = .{};
    for (texture.retire_ancestors, texture.retire_deltas, 0..) |ancestor, delta, depth| {
        if (ancestor == 0 or delta.x < 0 or delta.y < 0 or delta.width < 0 or delta.height < 0 or
            delta.x > texture.retire_width or delta.y > texture.retire_height or
            delta.width > texture.retire_width - delta.x or delta.height > texture.retire_height - delta.y) break;
        rect.include(&patch, delta);
        if (patch.x < 0 or patch.y < 0 or patch.width < 0 or patch.height < 0 or
            patch.x > texture.retire_width or patch.y > texture.retire_height or
            patch.width > texture.retire_width - patch.x or patch.height > texture.retire_height - patch.y) break;
        const pixels = @as(i64, patch.width) * patch.height;
        if (pixels > 16384 or pixels * 4 > @as(i64, texture.retire_width) * texture.retire_height) break;
        // Qualification only: force a two-or-more-revision union, even
        // when the newest fence is already signaled after prior readback.
        if (force_older and depth == 0) continue;
        for (&pool.entries) |*entry| {
            if (entry.name == 0 or entry.serial != ancestor or entry.width != texture.retire_width or
                entry.height != texture.retire_height or entry.format != texture.retire_format) continue;
            const status = c.eglClientWaitSync(pool.display, entry.fence, 0, 0);
            if (status == c.EGL_TIMEOUT_EXPIRED) {
                pool.busy += 1;
                continue;
            }
            if (status != c.EGL_CONDITION_SATISFIED) {
                pool.invalid += 1;
                remove(entry, true);
                continue;
            }
            const result: Claim = .{ .name = entry.name, .patch = patch };
            remove(entry, false);
            pool.claimed += 1;
            pool.older += @intFromBool(depth > 0);
            return result;
        }
    }
    return null;
}

pub fn outcome(ok: bool, proof_failed: bool) void {
    if (ok) pool.patched += 1 else pool.patch_failed += 1;
    if (proof_failed) pool.proof_failed += 1;
}

pub fn finish() void {
    if (pool.context == null) return;
    for (&pool.entries) |*entry| remove(entry, true);
    std.debug.print("clint-shm-retired offers={d} retired={d} attempts={d} claimed={d} older={d} patched={d} patch_failed={d} busy={d} invalid={d} evictions={d} peak_entries={d} peak_bytes={d} remaining_entries={d} remaining_bytes={d} proof_failed={d}\n", .{ pool.offers, pool.retired, pool.attempts, pool.claimed, pool.older, pool.patched, pool.patch_failed, pool.busy, pool.invalid, pool.evictions, pool.peak_count, pool.peak_bytes, pool.count, pool.bytes, pool.proof_failed });
    pool = .{};
}
