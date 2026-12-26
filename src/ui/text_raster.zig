//! Glyph rasters (cached, italic and color bitmaps) and blending them into premultiplied ARGB.

const gpa = @import("memory").gpa;
const text = @import("text.zig");
const c = text.c;
const Color = text.Color;
const Face = text.Face;
const GlyphKey = text.GlyphKey;
const CachedGlyph = text.CachedGlyph;

pub fn copyBitmapRows(bitmap: c.FT_Bitmap, cols: i32, rows: i32, bpp: i32) ?[]u8 {
    if (cols <= 0 or rows <= 0) return null;
    const count: usize = @intCast(cols * rows * bpp);
    const copy = gpa.alloc(u8, count) catch return null;
    const pitch: i32 = bitmap.pitch;
    var row: i32 = 0;
    while (row < rows) : (row += 1) {
        // A negative pitch means FreeType handed back a bottom-up bitmap;
        // either way row 0 of the copy is the top row.
        const source_offset = @as(isize, row) * @as(isize, pitch);
        const source: [*]const u8 = @ptrCast(bitmap.buffer + @as(usize, @intCast(if (pitch < 0) source_offset + @as(isize, rows - 1) * -@as(isize, pitch) else source_offset)));
        const dest_off: usize = @intCast(row * cols * bpp);
        @memcpy(copy[dest_off..][0..@intCast(cols * bpp)], source[0..@intCast(cols * bpp)]);
    }
    return copy;
}

pub fn scaleBgra(src: []const u8, src_w: i32, src_h: i32, dst_w: i32, dst_h: i32) ?[]u8 {
    const sw: usize = @intCast(src_w);
    const sh: usize = @intCast(src_h);
    const dw: usize = @intCast(dst_w);
    const dh: usize = @intCast(dst_h);
    const dst = gpa.alloc(u8, dw * dh * 4) catch return null;
    if (src_w == dst_w and src_h == dst_h) {
        @memcpy(dst, src[0 .. dw * dh * 4]);
        return dst;
    }
    var y: usize = 0;
    while (y < dh) : (y += 1) {
        const sy = @as(f32, @floatFromInt(y)) * @as(f32, @floatFromInt(src_h)) / @as(f32, @floatFromInt(dst_h));
        const y0: usize = @min(@as(usize, @intFromFloat(@floor(sy))), sh - 1);
        const y1: usize = @min(y0 + 1, sh - 1);
        const fy = sy - @as(f32, @floatFromInt(y0));
        var x: usize = 0;
        while (x < dw) : (x += 1) {
            const sx = @as(f32, @floatFromInt(x)) * @as(f32, @floatFromInt(src_w)) / @as(f32, @floatFromInt(dst_w));
            const x0: usize = @min(@as(usize, @intFromFloat(@floor(sx))), sw - 1);
            const x1: usize = @min(x0 + 1, sw - 1);
            const fx = sx - @as(f32, @floatFromInt(x0));
            const dst_i = (y * dw + x) * 4;
            var channel: usize = 0;
            while (channel < 4) : (channel += 1) {
                const s00 = @as(f32, @floatFromInt(src[(y0 * sw + x0) * 4 + channel]));
                const s10 = @as(f32, @floatFromInt(src[(y0 * sw + x1) * 4 + channel]));
                const s01 = @as(f32, @floatFromInt(src[(y1 * sw + x0) * 4 + channel]));
                const s11 = @as(f32, @floatFromInt(src[(y1 * sw + x1) * 4 + channel]));
                const value = s00 * (1 - fx) * (1 - fy) + s10 * fx * (1 - fy) + s01 * (1 - fx) * fy + s11 * fx * fy;
                dst[dst_i + channel] = @intFromFloat(@max(0, @min(value + 0.5, 255)));
            }
        }
    }
    return dst;
}

pub fn glyphBitmap(face: *Face, face_id: u32, index: u32, italic: bool) ?CachedGlyph {
    return glyphBitmapAt(face, face_id, index, italic, 0);
}

/// Manrope has no hinting instructions, so at small sizes the stems of g, q or
/// d can fill a pixel column while those of n, r or u straddle two and look
/// fainter. Returns the shift, at most a quarter pixel either way, at which
/// this glyph's own strokes land cleanest: where its coverage is least spread
/// out. Shapes and advances stay as they are.
fn cleanestShift(face: *Face, index: u32) c.FT_Pos {
    var best: c.FT_Pos = 0;
    var best_score: u64 = 0;
    for ([_]c.FT_Pos{ 0, -16, 16 }) |shift| {
        var delta: c.FT_Vector = .{ .x = shift, .y = 0 };
        c.FT_Set_Transform(face.ft_face, null, &delta);
        defer c.FT_Set_Transform(face.ft_face, null, null);
        if (c.FT_Load_Glyph(face.ft_face, index, face.flags) != 0) return 0;
        if (c.FT_Render_Glyph(face.ft_face.*.glyph, c.FT_RENDER_MODE_NORMAL) != 0) return 0;
        const bitmap = face.ft_face.*.glyph.*.bitmap;
        if (bitmap.pixel_mode != c.FT_PIXEL_MODE_GRAY or bitmap.width == 0 or bitmap.rows == 0) return 0;
        const pixels = copyBitmapRows(bitmap, @intCast(bitmap.width), @intCast(bitmap.rows), 1) orelse return 0;
        defer gpa.free(pixels);
        var score: u64 = 0;
        for (pixels) |coverage| score += @as(u64, coverage) * coverage;
        // Stay put unless moving clearly helps.
        if (score * 50 > best_score * 51) {
            best = shift;
            best_score = score;
        }
    }
    return best;
}

/// On a cache miss FreeType translates the hinted outline by 0, 1/4, 1/2
/// or 3/4 of a device pixel before computing grayscale coverage.
pub fn glyphBitmapAt(face: *Face, face_id: u32, index: u32, italic: bool, phase: u2) ?CachedGlyph {
    const slant = italic and !face.color;
    const key = GlyphKey{ .face = face_id, .size = face.set_size, .index = index, .italic = slant, .phase = phase };
    if (text.glyph_cache.get(key)) |cached| return cached;

    // Manrope has no italic face. Slant the outline after hinting, keeping
    // advances and baselines intact, and restore the shared face immediately.
    var matrix: c.FT_Matrix = .{ .xx = 65536, .xy = 13930, .yx = 0, .yy = 65536 };
    const nudge = if (!slant and phase == 0 and text.nudgesGlyphs(face)) cleanestShift(face, index) else 0;
    var delta: c.FT_Vector = .{ .x = @as(c.FT_Pos, phase) * 16 + nudge, .y = 0 };
    const moved = slant or delta.x != 0;
    if (moved) c.FT_Set_Transform(face.ft_face, if (slant) &matrix else null, &delta);
    defer if (moved) c.FT_Set_Transform(face.ft_face, null, null);
    if (c.FT_Load_Glyph(face.ft_face, index, face.flags) != 0) return null;
    if (c.FT_Render_Glyph(face.ft_face.*.glyph, c.FT_RENDER_MODE_NORMAL) != 0) return null;

    const glyph_slot = face.ft_face.*.glyph;
    const bitmap = glyph_slot.*.bitmap;
    const cols: i32 = @intCast(bitmap.width);
    const rows: i32 = @intCast(bitmap.rows);

    var pixels: []u8 = &.{};
    var out_cols = cols;
    var out_rows = rows;
    var out_left = glyph_slot.*.bitmap_left;
    var out_top = glyph_slot.*.bitmap_top;
    var is_color = false;

    if (bitmap.pixel_mode == c.FT_PIXEL_MODE_BGRA and cols > 0 and rows > 0) {
        const src = copyBitmapRows(bitmap, cols, rows, 4) orelse return null;
        is_color = true;
        const want_px: i32 = @max(1, @as(i32, @intCast(@divTrunc(face.set_size + 32, 64))));
        if (rows != want_px) {
            const dst_h = want_px;
            const dst_w: i32 = @max(1, @divTrunc(cols * want_px, rows));
            if (scaleBgra(src, cols, rows, dst_w, dst_h)) |scaled| {
                gpa.free(src);
                pixels = scaled;
                out_cols = dst_w;
                out_rows = dst_h;
                out_left = @divTrunc(glyph_slot.*.bitmap_left * dst_w, cols);
                out_top = @divTrunc(glyph_slot.*.bitmap_top * dst_h, rows);
            } else {
                pixels = src;
            }
        } else {
            pixels = src;
        }
    } else if (bitmap.pixel_mode == c.FT_PIXEL_MODE_GRAY and cols > 0 and rows > 0) {
        pixels = copyBitmapRows(bitmap, cols, rows, 1) orelse &.{};
    }

    const cached = CachedGlyph{
        .pixels = pixels,
        .cols = if (pixels.len == 0) 0 else out_cols,
        .rows = if (pixels.len == 0) 0 else out_rows,
        .left = out_left,
        .top = out_top,
        .color = is_color,
    };
    text.glyph_cache.put(gpa, key, cached) catch {
        if (pixels.len > 0) gpa.free(pixels);
        return .{ .pixels = &.{}, .cols = 0, .rows = 0, .left = cached.left, .top = cached.top };
    };
    return cached;
}

pub fn snap26_6(value: c.FT_Pos) i32 {
    return @intCast(@divFloor(value + 32, 64));
}

pub fn blendBitmap(
    pixels: []u32,
    width: i32,
    height: i32,
    clip_x0: i32,
    clip_y0: i32,
    clip_x1: i32,
    clip_y1: i32,
    origin_x: i32,
    origin_y: i32,
    glyph: CachedGlyph,
    color: Color,
) void {
    // Four pixels need sixteen float lanes. Splitting them across four
    // narrow registers costs more than it saves on small UI glyphs.
    const wide = (@import("std").simd.suggestVectorLength(f32) orelse 1) >= 8;
    blendBitmapMode(wide, pixels, width, height, clip_x0, clip_y0, clip_x1, clip_y1, origin_x, origin_y, glyph, color);
}

inline fn blendBitmapMode(
    comptime wide: bool,
    pixels: []u32,
    width: i32,
    height: i32,
    clip_x0: i32,
    clip_y0: i32,
    clip_x1: i32,
    clip_y1: i32,
    origin_x: i32,
    origin_y: i32,
    glyph: CachedGlyph,
    color: Color,
) void {
    const x_start: i32 = @max(clip_x0, @max(0, origin_x));
    const y_start: i32 = @max(clip_y0, @max(0, origin_y));
    const x_end: i32 = @min(@min(clip_x1, width), origin_x + glyph.cols);
    const y_end: i32 = @min(@min(clip_y1, height), origin_y + glyph.rows);

    // Opaque interiors are common at larger sizes. Avoid reading the
    // destination and doing four blends for a pixel we will overwrite.
    const is_opaque = color.a == 1;
    const solid = if (is_opaque) (0xff000000 | (byte(color.r) << 16) | (byte(color.g) << 8) | byte(color.b)) else 0;
    const ink = inkChannels(color);
    const group_ink = @shuffle(f32, ink, undefined, [16]i32{
        0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3,
    });
    var py: i32 = y_start;
    while (py < y_end) : (py += 1) {
        const source_row: usize = @intCast((py - origin_y) * glyph.cols);
        var px: i32 = x_start;
        while (wide and @as(i64, px) + 4 <= @as(i64, x_end)) : (px += 4) {
            const offset = source_row + @as(usize, @intCast(px - origin_x));
            const mask: @Vector(4, u8) = glyph.pixels[offset..][0..4].*;
            if (@as(u32, @bitCast(mask)) == 0) continue;
            const dest = pixels[@intCast(py * width + px)..][0..4];
            if (is_opaque and @as(u32, @bitCast(mask)) == 0xffffffff) {
                @memset(dest, solid);
                continue;
            }
            const coverage = @as(@Vector(4, f32), @floatFromInt(mask)) / @as(@Vector(4, f32), @splat(255));
            const alpha = @as(@Vector(4, f32), @splat(color.a)) * coverage;
            const opacity = @shuffle(f32, alpha, undefined, [16]i32{
                0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3,
            });
            dest.* = @bitCast(blendChannels(16, group_ink, @bitCast(dest.*), opacity));
        }
        while (px < x_end) : (px += 1) {
            const value = glyph.pixels[source_row + @as(usize, @intCast(px - origin_x))];
            if (value == 0) continue;
            const dst = &pixels[@intCast(py * width + px)];
            if (is_opaque and value == 255) {
                dst.* = solid;
            } else {
                const coverage = @as(f32, @floatFromInt(value)) / 255.0;
                dst.* = @bitCast(blendChannels(4, ink, @bitCast(dst.*), @splat(color.a * coverage)));
            }
        }
    }
}

pub fn blendColorBitmap(
    pixels: []u32,
    width: i32,
    height: i32,
    clip_x0: i32,
    clip_y0: i32,
    clip_x1: i32,
    clip_y1: i32,
    origin_x: i32,
    origin_y: i32,
    glyph: CachedGlyph,
    color_a: f32,
) void {
    if (color_a <= 0) return;
    const x_start = @max(clip_x0, @max(0, origin_x));
    const y_start = @max(clip_y0, @max(0, origin_y));
    const x_end = @min(@min(clip_x1, width), origin_x + glyph.cols);
    const y_end = @min(@min(clip_y1, height), origin_y + glyph.rows);

    var py = y_start;
    while (py < y_end) : (py += 1) {
        const source_row: usize = @intCast((py - origin_y) * glyph.cols * 4);
        var px = x_start;
        while (px < x_end) : (px += 1) {
            const off = source_row + @as(usize, @intCast(px - origin_x)) * 4;
            const src_b = glyph.pixels[off];
            const src_g = glyph.pixels[off + 1];
            const src_r = glyph.pixels[off + 2];
            const src_a = glyph.pixels[off + 3];
            if (src_a == 0) continue;
            blendColorPixel(&pixels[@intCast(py * width + px)], src_r, src_g, src_b, src_a, color_a);
        }
    }
}

pub fn blendColorPixel(destination: *u32, src_r: u8, src_g: u8, src_b: u8, src_a: u8, color_a: f32) void {
    const sa = @as(f32, @floatFromInt(src_a)) / 255.0 * color_a;
    const sr = @as(f32, @floatFromInt(src_r)) / 255.0 * color_a;
    const sg = @as(f32, @floatFromInt(src_g)) / 255.0 * color_a;
    const sb = @as(f32, @floatFromInt(src_b)) / 255.0 * color_a;
    const inverse = 1.0 - sa;
    const value = destination.*;
    const da = @as(f32, @floatFromInt((value >> 24) & 0xff)) / 255.0;
    const dr = @as(f32, @floatFromInt((value >> 16) & 0xff)) / 255.0;
    const dg = @as(f32, @floatFromInt((value >> 8) & 0xff)) / 255.0;
    const db = @as(f32, @floatFromInt(value & 0xff)) / 255.0;
    const a = sa + da * inverse;
    const r = sr + dr * inverse;
    const g = sg + dg * inverse;
    const b = sb + db * inverse;
    destination.* = (byte(a) << 24) | (byte(r) << 16) | (byte(g) << 8) | byte(b);
}

pub inline fn blendPixel(destination: *u32, color: Color, coverage_a: f32) void {
    const ink = inkChannels(color);
    destination.* = @bitCast(blendChannels(4, ink, @bitCast(destination.*), @splat(color.a * coverage_a)));
}

inline fn inkChannels(color: Color) @Vector(4, f32) {
    const little = @import("builtin").cpu.arch.endian() == .little;
    return if (little) .{ color.b, color.g, color.r, 1 } else .{ 1, color.r, color.g, color.b };
}

// Use the same premultiplied arithmetic and rounding for groups and tails.
inline fn blendChannels(comptime lanes: usize, ink: @Vector(lanes, f32), pixels: @Vector(lanes, u8), a: @Vector(lanes, f32)) @Vector(lanes, u8) {
    const F = @Vector(lanes, f32);
    const dst: F = @floatFromInt(pixels);
    const unit: F = @splat(255);
    const result = ink * a + (dst / unit) * (@as(F, @splat(1)) - a);
    const bounded = @max(@as(F, @splat(0)), @min(result, @as(F, @splat(1))));
    return @intFromFloat(bounded * unit + @as(F, @splat(0.5)));
}

// Rounds like @round for the [0,1] inputs this takes, without the call into
// compiler_rt's roundf that @round compiles to on a baseline x86_64 target
// (no SSE4.1 roundss). It runs four times per blended pixel, so that call
// showed up as ~15% of a start menu frame.
pub inline fn byte(value: f32) u32 {
    return @intFromFloat(@max(0, @min(value, 1)) * 255 + 0.5);
}

pub fn devicePixels(logical: i32, scale: f32) i32 {
    return @intFromFloat(@round(@as(f32, @floatFromInt(logical)) * scale));
}

test "clipped glyph groups and tails match individual pixel blends in both modes" {
    const std = @import("std");
    const mask = [_]u8{ 0, 0, 0, 0, 255, 255, 255, 255, 1, 0, 254, 255, 67, 128, 93 };
    const glyph = CachedGlyph{ .pixels = &mask, .cols = mask.len, .rows = 1, .left = 0, .top = 0 };
    for ([_]f32{ 1, 0.6, 0 }) |alpha| {
        const ink = Color{ .r = 0.23, .g = 0.56, .b = 0.99, .a = alpha };
        for (0..4) |start| {
            const initial: [mask.len + 2]u32 = @splat(0x80402010);
            var expected = initial;
            for (mask[start..], start..) |value, x| {
                blendPixel(&expected[x + 1], ink, @as(f32, @floatFromInt(value)) / 255);
            }
            // The wide vector expression must compile and execute even
            // when the production CPU selection chooses only the scalar path.
            inline for (.{ false, true }) |wide| {
                var actual = initial;
                blendBitmapMode(wide, &actual, actual.len, 1, @intCast(start + 1), 0, actual.len, 1, 1, 0, glyph, ink);
                try std.testing.expectEqualSlices(u32, &expected, &actual);
            }
            var selected = initial;
            blendBitmap(&selected, selected.len, 1, @intCast(start + 1), 0, selected.len, 1, 1, 0, glyph, ink);
            try std.testing.expectEqualSlices(u32, &expected, &selected);
        }
    }
}

test "clipped glyph groups reject empty and extreme signed clip bounds" {
    const std = @import("std");
    const mask = [_]u8{ 255, 255, 255, 255 };
    const glyph = CachedGlyph{ .pixels = &mask, .cols = mask.len, .rows = 1, .left = 0, .top = 0 };
    const ink = Color{ .r = 1, .g = 1, .b = 1, .a = 1 };
    const initial: [4]u32 = @splat(0x80402010);
    inline for (.{ false, true }) |wide| {
        var actual = initial;
        blendBitmapMode(wide, &actual, actual.len, 1, 0, 0, -1, 1, 0, 0, glyph, ink);
        try std.testing.expectEqualSlices(u32, &initial, &actual);
        blendBitmapMode(wide, &actual, actual.len, 1, std.math.maxInt(i32) - 2, 0, actual.len, 1, 0, 0, glyph, ink);
        try std.testing.expectEqualSlices(u32, &initial, &actual);
    }
}
