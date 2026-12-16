//! Build-time tool: renders a neumorphic Plymouth splash for every shipped
//! theme with relief, in that theme's own colours and lighting.
//!
//!   rediwm-splashgen <themes dir> <logo svg> <script template> <output dir> <installed themes dir>
//!
//! Each theme `<id>.toml` with `relief_depth > 0` becomes
//! `<output>/rediwm-<id>/` with `rediwm-<id>.plymouth`, `rediwm.script` and
//! the images the script places. Images are drawn for a screen
//! `reference_height` pixels high; the script scales them to the real one.
//!
//! The relief is `ui/relief.zig`, the same signed-distance shadows as the
//! desktop's controls, so the splash reads as the same material. Only colours
//! and relief tokens are read from the TOML (a full `ui.theme` would pull the
//! text stack into a host tool). The splash shows no account data: root
//! builds the initramfs that carries it (plans/greeter-handover.md, "After
//! stage 5").
const std = @import("std");
const Io = std.Io;
const c = @import("c_gfx");
const relief = @import("ui/relief.zig");
const sdf = @import("ui/sdf.zig");

const Handle = opaque {};
const GError = opaque {};
const Rectangle = extern struct { x: f64 = 0, y: f64 = 0, width: f64, height: f64 };
extern fn rsvg_handle_new_from_data([*]const u8, usize, *?*GError) ?*Handle;
extern fn rsvg_handle_render_document(*Handle, *c.cairo_t, *const Rectangle, *?*GError) c_int;
extern fn g_object_unref(*anyopaque) void;

/// Screen height the images are drawn for (4K); the script scales by
/// `Window.GetHeight() / reference_height`, so 1440p and 1080p only shrink.
pub const reference_height = 2160;

/// Element sizes at `reference_height`, in pixels.
const disc_diameter = 300;
const logo_size = 150;
const groove_width = 420;
const groove_height = 16;
const fill_height = 8;
const field_width = 560;
const field_height = 64;
const field_radius = 18;
const bullet_diameter = 14;
/// How much larger than the theme's control relief each element's is: the
/// theme's depth is for a 24 px control at scale 1, the disc is far bigger.
const disc_relief_scale = 9;
const control_relief_scale = 2.5;

/// What the splash takes from a theme.
pub const Tokens = struct {
    surface: [4]f32,
    text: [4]f32,
    accent: [4]f32,
    depth: f32 = 0,
    softness: f32 = 0,
    light_angle: f32 = 135,
    dark: [4]f32 = .{ 0, 0, 0, 0 },
    light: [4]f32 = .{ 0, 0, 0, 0 },

    pub fn hasRelief(tokens: Tokens) bool {
        return tokens.depth > 0 and (tokens.dark[3] > 0 or tokens.light[3] > 0);
    }

    /// `relief.Spec.from` for these tokens, scaled for one element.
    pub fn spec(tokens: Tokens, scale: f32) relief.Spec {
        const radians = tokens.light_angle * (std.math.pi / 180.0);
        const soft = if (tokens.softness > 0) tokens.softness else tokens.depth * 1.5;
        return .{
            .depth = tokens.depth * scale,
            .softness = @max(soft * scale, 1),
            .light_x = @cos(radians),
            .light_y = -@sin(radians),
            .dark = tokens.dark,
            .light = tokens.light,
        };
    }
};

/// Reads the splash's tokens from a theme TOML's `[theme]` table. Colour
/// syntax is `ui/theme_file.zig`'s.
pub fn parseTokens(toml: []const u8) !Tokens {
    var surface: ?[4]f32 = null;
    var app_fg: ?[4]f32 = null;
    var window_fg: ?[4]f32 = null;
    var accent: ?[4]f32 = null;
    var tokens: Tokens = .{ .surface = undefined, .text = undefined, .accent = undefined };
    var in_theme = false;
    var lines = std.mem.splitScalar(u8, toml, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_theme = std.mem.eql(u8, line, "[theme]");
            continue;
        }
        if (!in_theme) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        var value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (value.len >= 2 and value[0] == '"') {
            const end = std.mem.indexOfScalarPos(u8, value, 1, '"') orelse return error.UnterminatedString;
            value = value[1..end];
        } else if (std.mem.indexOfScalar(u8, value, '#')) |comment| {
            value = std.mem.trim(u8, value[0..comment], " \t");
        }
        if (std.mem.eql(u8, key, "app_bg")) surface = try parseColor(value) else if (std.mem.eql(u8, key, "app_fg")) app_fg = try parseColor(value) else if (std.mem.eql(u8, key, "window_fg")) window_fg = try parseColor(value) else if (std.mem.eql(u8, key, "accent")) accent = try parseColor(value) else if (std.mem.eql(u8, key, "relief_depth")) tokens.depth = try std.fmt.parseFloat(f32, value) else if (std.mem.eql(u8, key, "relief_softness")) tokens.softness = try std.fmt.parseFloat(f32, value) else if (std.mem.eql(u8, key, "relief_light_angle")) tokens.light_angle = try std.fmt.parseFloat(f32, value) else if (std.mem.eql(u8, key, "relief_dark")) tokens.dark = try parseColor(value) else if (std.mem.eql(u8, key, "relief_light")) tokens.light = try parseColor(value);
    }
    tokens.surface = surface orelse return error.MissingAppBg;
    tokens.surface[3] = 1;
    tokens.text = app_fg orelse window_fg orelse return error.MissingForeground;
    tokens.accent = accent orelse return error.MissingAccent;
    return tokens;
}

fn parseColor(text: []const u8) ![4]f32 {
    return @import("ui/theme_file.zig").parseColor(text);
}

/// A straight-alpha RGBA image being built, composited front to back with
/// `over`, written premultiplied through cairo.
const Canvas = struct {
    w: usize,
    h: usize,
    /// Premultiplied RGBA.
    pixels: []([4]f32),

    fn init(a: std.mem.Allocator, w: usize, h: usize) !Canvas {
        const pixels = try a.alloc([4]f32, w * h);
        @memset(pixels, .{ 0, 0, 0, 0 });
        return .{ .w = w, .h = h, .pixels = pixels };
    }

    fn deinit(canvas: *Canvas, a: std.mem.Allocator) void {
        a.free(canvas.pixels);
    }

    /// Composites straight `color` at `strength` (0 to 1) over pixel (x, y).
    fn over(canvas: *Canvas, x: usize, y: usize, color: [4]f32, strength: f32) void {
        const alpha = color[3] * std.math.clamp(strength, 0, 1);
        if (alpha <= 0) return;
        const dst = &canvas.pixels[y * canvas.w + x];
        inline for (0..3) |i| dst[i] = color[i] * alpha + dst[i] * (1 - alpha);
        dst[3] = alpha + dst[3] * (1 - alpha);
    }

    /// Draws `shape` filled with `fill` and lit by `spec`, raised out of or
    /// inset into the surface. The pixel centre is sampled.
    fn shape(canvas: *Canvas, box: relief.Shape, fill: [4]f32, spec: relief.Spec, raised: bool) void {
        for (0..canvas.h) |y| for (0..canvas.w) |x| {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const inside = sdf.coverage(sdf.sdRoundedBox(px, py, box.x, box.y, box.w, box.h, box.radius));
            if (raised) {
                const pair = relief.raised(spec, box, px, py);
                canvas.over(x, y, spec.dark, pair.dark);
                canvas.over(x, y, spec.light, pair.light);
                canvas.over(x, y, fill, inside);
            } else {
                canvas.over(x, y, fill, inside);
                const pair = relief.inset(spec, box, px, py);
                canvas.over(x, y, spec.dark, pair.dark);
                canvas.over(x, y, spec.light, pair.light);
            }
        };
    }

    /// Writes the canvas as a PNG, first letting `draw` add to it with cairo.
    fn writePng(canvas: *const Canvas, png_path: [:0]const u8, draw: ?*const fn (*c.cairo_t, ?*const anyopaque) anyerror!void, context: ?*const anyopaque) !void {
        const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, @intCast(canvas.w), @intCast(canvas.h)) orelse return error.CairoFailed;
        defer c.cairo_surface_destroy(surface);
        c.cairo_surface_flush(surface);
        const data = c.cairo_image_surface_get_data(surface) orelse return error.CairoFailed;
        const stride: usize = @intCast(c.cairo_image_surface_get_stride(surface));
        for (0..canvas.h) |y| {
            const row: [*]align(4) u32 = @ptrCast(@alignCast(data + y * stride));
            for (0..canvas.w) |x| {
                const p = canvas.pixels[y * canvas.w + x];
                const channel = struct {
                    fn of(v: f32) u32 {
                        return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
                    }
                }.of;
                row[x] = channel(p[3]) << 24 | channel(p[0]) << 16 | channel(p[1]) << 8 | channel(p[2]);
            }
        }
        c.cairo_surface_mark_dirty(surface);
        if (draw) |paint| {
            const cr = c.cairo_create(surface) orelse return error.CairoFailed;
            defer c.cairo_destroy(cr);
            try paint(cr, context);
        }
        c.cairo_surface_flush(surface);
        if (c.cairo_surface_write_to_png(surface, png_path.ptr) != c.CAIRO_STATUS_SUCCESS) return error.PngWriteFailed;
    }
};

const LogoDraw = struct { svg: []const u8, x: f64, y: f64, size: f64, color: [4]f32 };

fn drawLogo(cr: *c.cairo_t, context: ?*const anyopaque) anyerror!void {
    const logo: *const LogoDraw = @ptrCast(@alignCast(context.?));
    var err: ?*GError = null;
    const handle = rsvg_handle_new_from_data(logo.svg.ptr, logo.svg.len, &err) orelse return error.SvgParseFailed;
    defer g_object_unref(handle);
    const viewport = Rectangle{ .x = logo.x, .y = logo.y, .width = logo.size, .height = logo.size };
    // The logo's shape only, in the theme's text colour: its own white
    // vanishes on a light surface.
    c.cairo_push_group(cr);
    if (rsvg_handle_render_document(handle, cr, &viewport, &err) == 0) {
        c.cairo_pattern_destroy(c.cairo_pop_group(cr));
        return error.SvgRenderFailed;
    }
    const shape = c.cairo_pop_group(cr) orelse return error.CairoFailed;
    defer c.cairo_pattern_destroy(shape);
    c.cairo_set_source_rgba(cr, logo.color[0], logo.color[1], logo.color[2], logo.color[3]);
    c.cairo_mask(cr, shape);
}

fn ceilPx(v: f32) usize {
    return @intFromFloat(@ceil(v));
}

/// Renders one theme's images into `dir`.
fn renderImages(a: std.mem.Allocator, dir: []const u8, tokens: Tokens, logo_svg: []const u8) !void {
    const disc_spec = tokens.spec(disc_relief_scale);
    const control_spec = tokens.spec(control_relief_scale);

    // The disc: raised out of the surface, the logo on it.
    {
        const margin: f32 = @ceil(disc_spec.reach()) + 1;
        const side = ceilPx(disc_diameter + 2 * margin);
        var canvas = try Canvas.init(a, side, side);
        defer canvas.deinit(a);
        canvas.shape(.{ .x = margin, .y = margin, .w = disc_diameter, .h = disc_diameter, .radius = disc_diameter / 2 }, tokens.surface, disc_spec, true);
        const centre = @as(f64, @floatFromInt(side)) / 2;
        const logo: LogoDraw = .{ .svg = logo_svg, .x = centre - logo_size / 2, .y = centre - logo_size / 2, .size = logo_size, .color = tokens.text };
        try canvas.writePng(try path(a, dir, "disc.png"), drawLogo, &logo);
    }

    // The progress groove and the password field: inset into the surface.
    // Inset shadows stay inside the shape, so the images are the shape.
    inline for (.{
        .{ "groove.png", groove_width, groove_height, groove_height / 2 },
        .{ "field.png", field_width, field_height, field_radius },
    }) |entry| {
        var canvas = try Canvas.init(a, entry[1], entry[2]);
        defer canvas.deinit(a);
        canvas.shape(.{ .x = 0, .y = 0, .w = entry[1], .h = entry[2], .radius = entry[3] }, tokens.surface, control_spec, false);
        try canvas.writePng(try path(a, dir, entry[0]), null, null);
    }

    // The progress fill: an accent pill in three parts, so the script can
    // stretch the middle without bending the round ends.
    {
        const half = fill_height / 2;
        var canvas = try Canvas.init(a, fill_height, fill_height);
        defer canvas.deinit(a);
        const flat: relief.Spec = .{ .depth = 0, .softness = 1, .light_x = 0, .light_y = 0, .dark = .{ 0, 0, 0, 0 }, .light = .{ 0, 0, 0, 0 } };
        canvas.shape(.{ .x = 0, .y = 0, .w = fill_height, .h = fill_height, .radius = half }, tokens.accent, flat, true);
        inline for (.{ .{ "fill-left.png", 0, half }, .{ "fill-middle.png", half, 1 }, .{ "fill-right.png", half, half } }) |part| {
            var slice = try Canvas.init(a, part[2], fill_height);
            defer slice.deinit(a);
            for (0..fill_height) |y| for (0..part[2]) |x| {
                slice.pixels[y * part[2] + x] = canvas.pixels[y * fill_height + @min(part[1] + x, fill_height - 1)];
            };
            try slice.writePng(try path(a, dir, part[0]), null, null);
        }
    }

    // A password bullet: an accent dot.
    {
        var canvas = try Canvas.init(a, bullet_diameter, bullet_diameter);
        defer canvas.deinit(a);
        const flat: relief.Spec = .{ .depth = 0, .softness = 1, .light_x = 0, .light_y = 0, .dark = .{ 0, 0, 0, 0 }, .light = .{ 0, 0, 0, 0 } };
        canvas.shape(.{ .x = 0, .y = 0, .w = bullet_diameter, .h = bullet_diameter, .radius = bullet_diameter / 2 }, tokens.accent, flat, true);
        try canvas.writePng(try path(a, dir, "bullet.png"), null, null);
    }
}

fn path(a: std.mem.Allocator, dir: []const u8, name: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, name }, 0);
}

/// The script template with this theme's colours filled in.
pub fn fillScript(a: std.mem.Allocator, template: []const u8, tokens: Tokens) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var rest = template;
    while (std.mem.indexOfScalar(u8, rest, '@')) |start| {
        const end = std.mem.indexOfScalarPos(u8, rest, start + 1, '@') orelse return error.UnterminatedPlaceholder;
        try out.appendSlice(a, rest[0..start]);
        const name = rest[start + 1 .. end];
        const color: [4]f32 = if (std.mem.eql(u8, name, "SURFACE")) tokens.surface else if (std.mem.eql(u8, name, "TEXT")) tokens.text else if (std.mem.eql(u8, name, "REFERENCE_HEIGHT")) {
            try out.print(a, "{d}", .{reference_height});
            rest = rest[end + 1 ..];
            continue;
        } else return error.UnknownPlaceholder;
        try out.print(a, "{d:.4}, {d:.4}, {d:.4}", .{ color[0], color[1], color[2] });
        rest = rest[end + 1 ..];
    }
    try out.appendSlice(a, rest);
    return out.toOwnedSlice(a);
}

pub fn main(init: std.process.Init) !void {
    const a = std.heap.c_allocator;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 6) {
        std.debug.print("usage: {s} <themes dir> <logo svg> <script template> <output dir> <installed themes dir>\n", .{args[0]});
        std.process.exit(2);
    }
    const cwd = Io.Dir.cwd();
    const logo_svg = try cwd.readFileAlloc(io, args[2], a, .limited(4 << 20));
    const template = try cwd.readFileAlloc(io, args[3], a, .limited(1 << 20));
    const out_dir = args[4];
    // Where the themes end up, for ImageDir and ScriptFile. Plymouth finds
    // themes only in its own datadir, /usr/share/plymouth/themes.
    const installed = args[5];
    try cwd.createDirPath(io, out_dir);

    var themes = try cwd.openDir(io, args[1], .{ .iterate = true });
    defer themes.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = themes.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".toml")) continue;
        try names.append(a, try a.dupe(u8, entry.name[0 .. entry.name.len - ".toml".len]));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.less);

    for (names.items) |id| {
        const toml_name = try std.fmt.allocPrint(a, "{s}.toml", .{id});
        const toml = try themes.readFileAlloc(io, toml_name, a, .limited(1 << 20));
        const tokens = parseTokens(toml) catch |err| {
            std.debug.print("{s}: {s}\n", .{ toml_name, @errorName(err) });
            return err;
        };
        if (!tokens.hasRelief()) continue;

        const dir = try std.fmt.allocPrint(a, "{s}/rediwm-{s}", .{ out_dir, id });
        try cwd.createDirPath(io, dir);
        try renderImages(a, dir, tokens, logo_svg);

        const script = try fillScript(a, template, tokens);
        try cwd.writeFile(io, .{ .sub_path = try path(a, dir, "rediwm.script"), .data = script });

        const plymouth = try std.fmt.allocPrint(a,
            \\[Plymouth Theme]
            \\Name=RediWM ({s})
            \\Description=Neumorphic boot splash in the colours of the {s} theme.
            \\ModuleName=script
            \\
            \\[script]
            \\ImageDir={s}/rediwm-{s}
            \\ScriptFile={s}/rediwm-{s}/rediwm.script
            \\
        , .{ id, id, installed, id, installed, id });
        const plymouth_name = try std.fmt.allocPrint(a, "rediwm-{s}.plymouth", .{id});
        try cwd.writeFile(io, .{ .sub_path = try path(a, dir, plymouth_name), .data = plymouth });
    }
}

test parseTokens {
    const tokens = try parseTokens(
        \\[meta]
        \\id = "x"
        \\accent = "#000000"
        \\[theme]
        \\app_bg = "rgba(32,34,38,1.000)"
        \\window_fg = "#ECEDEF"
        \\accent = "rgba(255,23,68,1.000)"  # the red
        \\relief_depth = 2.0
        \\relief_light_angle =135.0
        \\relief_dark = "rgba(0,0,0,0.360)"
        \\relief_light = "rgba(255,255,255,0.240)"
    );
    try std.testing.expect(tokens.hasRelief());
    try std.testing.expectApproxEqAbs(@as(f32, 32.0 / 255.0), tokens.surface[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 236.0 / 255.0), tokens.text[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), tokens.accent[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 135), tokens.light_angle, 1e-6);
    // Softness falls back to 1.5 x depth, as relief.Spec.from does.
    try std.testing.expectApproxEqAbs(@as(f32, 3), tokens.spec(1).softness, 1e-6);

    const flat = try parseTokens("[theme]\napp_bg = \"#101010\"\nwindow_fg = \"#ffffff\"\naccent = \"#ff0000\"\n");
    try std.testing.expect(!flat.hasRelief());
    try std.testing.expectError(error.MissingAccent, parseTokens("[theme]\napp_bg = \"#101010\"\nwindow_fg = \"#ffffff\"\n"));
}

test fillScript {
    const tokens = try parseTokens("[theme]\napp_bg = \"#ff0000\"\nwindow_fg = \"#00ff00\"\naccent = \"#0000ff\"\n");
    const filled = try fillScript(std.testing.allocator, "bg(@SURFACE@) fg(@TEXT@) h=@REFERENCE_HEIGHT@", tokens);
    defer std.testing.allocator.free(filled);
    try std.testing.expectEqualStrings("bg(1.0000, 0.0000, 0.0000) fg(0.0000, 1.0000, 0.0000) h=2160", filled);
}
