//! Focused real-Cairo proof of the AppKit raster partition. No compositor,
//! display server, fonts or GPU required. Link Cairo when running this file:
//! zig test src/appkit_fractional_seam_test.zig -lc -lcairo
const std = @import("std");
const Partition = @import("app_kit/raster_partition.zig").Partition;
const t = std.testing;

const Surface = opaque {};
const Context = opaque {};
const Pattern = opaque {};
const Cairo = struct {
    extern fn cairo_image_surface_create(c_int, c_int, c_int) ?*Surface;
    extern fn cairo_image_surface_get_data(*Surface) [*]u8;
    extern fn cairo_image_surface_get_stride(*Surface) c_int;
    extern fn cairo_surface_flush(*Surface) void;
    extern fn cairo_surface_destroy(*Surface) void;
    extern fn cairo_create(*Surface) ?*Context;
    extern fn cairo_destroy(*Context) void;
    extern fn cairo_save(*Context) void;
    extern fn cairo_restore(*Context) void;
    extern fn cairo_set_operator(*Context, c_int) void;
    extern fn cairo_set_source_rgba(*Context, f64, f64, f64, f64) void;
    extern fn cairo_set_source_surface(*Context, *Surface, f64, f64) void;
    extern fn cairo_get_source(*Context) *Pattern;
    extern fn cairo_pattern_set_filter(*Pattern, c_int) void;
    extern fn cairo_rectangle(*Context, f64, f64, f64, f64) void;
    extern fn cairo_clip(*Context) void;
    extern fn cairo_fill(*Context) void;
    extern fn cairo_paint(*Context) void;
    extern fn cairo_scale(*Context, f64, f64) void;
    extern fn cairo_translate(*Context, f64, f64) void;
    extern fn cairo_status(*Context) c_int;
};

const Color = [4]f64;
const opaque_red: Color = .{ 1, 0, 0, 1 };
const opaque_blue: Color = .{ 0, 0, 1, 1 };
const opaque_green: Color = .{ 0, 1, 0, 1 };

fn num(v: i32) f64 {
    return @floatFromInt(v);
}
fn rounded(v: f64) i32 {
    return @intFromFloat(@round(v));
}
fn paintColor(cr: *Context, color: Color) void {
    Cairo.cairo_set_operator(cr, 1); // SOURCE
    Cairo.cairo_set_source_rgba(cr, color[0], color[1], color[2], color[3]);
}
fn pixel(surface: *Surface, x: i32, y: i32) u32 {
    const stride: usize = @intCast(Cairo.cairo_image_surface_get_stride(surface));
    const row = Cairo.cairo_image_surface_get_data(surface) + stride * @as(usize, @intCast(y));
    const data: [*]const u32 = @ptrCast(@alignCast(row));
    return data[@intCast(x)];
}

const Frame = struct {
    logical_w: i32 = 48,
    header: i32,
    body: i32,
    scale: f64,

    fn deviceW(self: Frame) i32 {
        return rounded(num(self.logical_w) * self.scale);
    }
    fn deviceH(self: Frame) i32 {
        return rounded(num(self.header + self.body) * self.scale);
    }
    fn partition(self: Frame) Partition {
        return Partition.init(self.header, self.body, self.deviceH()).?;
    }

    fn create(self: Frame) !*Surface {
        return Cairo.cairo_image_surface_create(0, self.deviceW(), self.deviceH()) orelse error.Cairo;
    }

    /// Uses the same partition, device clips and transforms as window_render.
    /// The body uses an independently rounded image with SOURCE and NEAREST,
    /// as the real Settings renderer does. Old mode reproduces the prior
    /// single-scale antialiased seam for the red-before-green witness.
    fn render(self: Frame, surface: *Surface, old: bool, header_color: Color, body_color: Color, damage: ?[2]i32) !void {
        const p = self.partition();
        const bw = self.deviceW();
        const bh = self.deviceH();
        const sx = num(bw) / num(self.logical_w);
        const sy = num(bh) / num(self.header + self.body);
        const cr = Cairo.cairo_create(surface) orelse return error.Cairo;
        defer Cairo.cairo_destroy(cr);
        if (damage) |rows| {
            const area = p.damageRect(self.logical_w, bw, .{ .x = 0, .y = rows[0], .w = self.logical_w, .h = rows[1] - rows[0] }).?;
            Cairo.cairo_rectangle(cr, num(area.x), num(area.y), num(area.w), num(area.h));
            Cairo.cairo_clip(cr);
        }

        if (self.header > 0) {
            Cairo.cairo_save(cr);
            if (!old) {
                Cairo.cairo_rectangle(cr, 0, 0, num(bw), num(p.seam));
                Cairo.cairo_clip(cr);
            }
            Cairo.cairo_scale(cr, sx, if (old) sy else p.headerScale());
            paintColor(cr, header_color);
            Cairo.cairo_rectangle(cr, 0, 0, num(self.logical_w), num(self.header));
            Cairo.cairo_fill(cr);
            Cairo.cairo_restore(cr);
        }
        const source_h = rounded(num(self.body) * self.scale);
        const image = Cairo.cairo_image_surface_create(0, bw, source_h) orelse return error.Cairo;
        defer Cairo.cairo_surface_destroy(image);
        const image_cr = Cairo.cairo_create(image) orelse return error.Cairo;
        defer Cairo.cairo_destroy(image_cr);
        paintColor(image_cr, body_color);
        Cairo.cairo_paint(image_cr);

        Cairo.cairo_save(cr);
        if (old) {
            Cairo.cairo_scale(cr, sx, sy);
            Cairo.cairo_translate(cr, 0, num(self.header));
            Cairo.cairo_rectangle(cr, 0, 0, num(self.logical_w), num(self.body));
            Cairo.cairo_clip(cr);
        } else {
            if (self.header > 0) {
                Cairo.cairo_rectangle(cr, 0, num(p.seam), num(bw), num(bh - p.seam));
                Cairo.cairo_clip(cr);
            }
            Cairo.cairo_translate(cr, 0, num(p.seam));
            Cairo.cairo_scale(cr, sx, p.bodyScale());
        }
        Cairo.cairo_scale(cr, num(self.logical_w) / num(bw), num(self.body) / num(source_h));
        Cairo.cairo_set_source_surface(cr, image, 0, 0);
        Cairo.cairo_pattern_set_filter(Cairo.cairo_get_source(cr), 3); // NEAREST
        Cairo.cairo_set_operator(cr, 1); // SOURCE
        Cairo.cairo_paint(cr);
        Cairo.cairo_restore(cr);
        Cairo.cairo_surface_flush(surface);
        try t.expectEqual(@as(c_int, 0), Cairo.cairo_status(cr));
    }

    fn expectRegions(self: Frame, surface: *Surface, header_alpha: u32, body_alpha: u32) !void {
        const seam = self.partition().seam;
        var y: i32 = 0;
        while (y < self.deviceH()) : (y += 1) {
            var x: i32 = 0;
            while (x < self.deviceW()) : (x += 1) {
                try t.expectEqual(if (y < seam) header_alpha else body_alpha, pixel(surface, x, y) >> 24);
            }
        }
    }
};

test "real Cairo exposes old fractional SOURCE seam but partition preserves opacity" {
    const seam_frame: Frame = .{ .header = 42, .body = 641, .scale = 1.25 };
    const old = try seam_frame.create();
    defer Cairo.cairo_surface_destroy(old);
    try seam_frame.render(old, true, opaque_red, opaque_blue, null);
    const seam = seam_frame.partition().seam;
    const old_alpha = pixel(old, 5, seam - 1) >> 24;
    try t.expect(old_alpha < 255);
    std.debug.print("old 125% seam alpha={d}; expected 255\n", .{old_alpha});

    for ([_]f64{ 1, 1.25, 1.5, 1.75, 2 }) |scale| {
        for ([_]i32{ 32, 41, 42, 55 }) |header| {
            const f: Frame = .{ .header = header, .body = 641, .scale = scale };
            const surface = try f.create();
            defer Cairo.cairo_surface_destroy(surface);
            try f.render(surface, false, opaque_red, opaque_blue, null);
            try f.expectRegions(surface, 255, 255);
        }
    }

    const no_header: Frame = .{ .header = 0, .body = 641, .scale = 1.25 };
    const plain = try no_header.create();
    defer Cairo.cairo_surface_destroy(plain);
    try no_header.render(plain, false, opaque_red, opaque_blue, null);
    try no_header.expectRegions(plain, 255, 255);
}

test "intentional translucent and transparent paints are replaced without opacity buildup" {
    for ([_]f64{ 1, 1.25, 1.5 }) |scale| {
        const f: Frame = .{ .header = 42, .body = 641, .scale = scale };
        const surface = try f.create();
        defer Cairo.cairo_surface_destroy(surface);
        const header_color: Color = .{ 1, 0, 0, 0.5 };
        const body_color: Color = .{ 0, 0, 1, 0.25 };
        try f.render(surface, false, header_color, body_color, null);
        try f.expectRegions(surface, 128, 64);
        try f.render(surface, false, header_color, body_color, null);
        try f.expectRegions(surface, 128, 64);
        try f.render(surface, false, header_color, .{ 0, 0, 0, 0 }, null);
        try f.expectRegions(surface, 128, 0);
    }
}

test "retained damage around the same logical seam equals full repaint within exact device bounds" {
    for ([_]f64{ 1, 1.25, 1.5 }) |scale| {
        const f: Frame = .{ .header = 42, .body = 641, .scale = scale };
        const before = try f.create();
        defer Cairo.cairo_surface_destroy(before);
        try f.render(before, false, opaque_red, opaque_blue, null);
        const after = try f.create();
        defer Cairo.cairo_surface_destroy(after);
        try f.render(after, false, opaque_green, opaque_green, null);
        for ([_][2]i32{
            .{ f.header - 1, f.header },
            .{ f.header, f.header + 1 },
            .{ f.header - 1, f.header + 1 },
        }) |damage| {
            const recycled = try f.create();
            defer Cairo.cairo_surface_destroy(recycled);
            try f.render(recycled, false, opaque_red, opaque_blue, null);
            try f.render(recycled, false, opaque_green, opaque_green, damage);
            const p = f.partition();
            const area = p.damageRect(f.logical_w, f.deviceW(), .{ .x = 0, .y = damage[0], .w = f.logical_w, .h = damage[1] - damage[0] }).?;
            const top = area.y;
            const bottom = area.y + area.h;
            var y: i32 = 0;
            while (y < f.deviceH()) : (y += 1) {
                var x: i32 = 0;
                while (x < f.deviceW()) : (x += 1) {
                    try t.expectEqual(pixel(if (y >= top and y < bottom) after else before, x, y), pixel(recycled, x, y));
                }
            }
        }
    }
}
