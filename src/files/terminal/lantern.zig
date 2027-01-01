//! Lantern cursor: while the cursor moves, text near it takes its color, a
//! halo breathes around it and embers rise from it. A move of more than a
//! few cells also scatters embers along its path. Everything fades within
//! about a second of the last move, then needs no frames.
//!
//! The look, its envelopes and its constants come from the MIT-licensed
//! ghostty-lantern-cursor and its kitty port; see LICENSE.lantern-cursor.
//! Those are shaders that find text by its pixels. Here the painter knows the
//! glyphs, so it tints their ink directly (`Tint`).
//!
//! Positions are logical pixels from the grid's origin. `State.step` samples
//! the clock; damage and painting both read that sample.
const std = @import("std");
const c = @import("c_gfx");
const ui = @import("ui");
const shell = ui.cairo;
const Region = ui.repaint.Region;
const Rect = ui.repaint.Rect;
const gpa = @import("memory").gpa;

/// The light holds, then releases, after the move that lit it.
const hold_ms = 150;
const release_ms = 250;
/// A cursor that jumps again sooner than this is a program redrawing.
const rest_ms = 30;
/// Columns one keystroke may move: a wide character.
const typing_cols = 2;

/// Reach of the tint in cells, its strength, and the contrast lit text gains.
const tint_cols = 8.0;
const tint_rows = 1.6;
const tint_intensity = 2.0;
const tint_contrast = 0.6;
/// Dark ink on light paper has no room for a hue: lift it to at most this
/// share of the paper's brightness.
const tint_lift = 0.35;
const tint_stops = 24;

const glow_intensity = 0.65;
/// The halo's falloff distance in cell widths.
const glow_radius = 0.8;
const glow_breath_ms = 833;
const glow_breath_min = 0.15;

const ember_life_ms = 600;
const ember_interval_ms = 71;
const ember_chance = 0.7;
const ember_intensity = 0.8;
const ember_size = 0.15;
const ember_big_chance = 0.15;
const ember_big_size = 1.7;
const ember_flare_chance = 0.25;
const ember_rise = 1.2;
const ember_drift = 0.5;
const jump_embers = 12;
const jump_ms = 200;
/// How much of the remaining path an ember left behind still travels.
const jump_inertia = 0.3;
/// Draw a spot's Gaussian this many sizes out, where under 1% is left.
const spot_extent = 2.2;

const max_embers = 40;

pub const Box = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,

    fn centerX(self: Box) f64 {
        return self.x + self.w / 2;
    }
    fn centerY(self: Box) f64 {
        return self.y + self.h / 2;
    }
};

/// The cursor for this frame: its cell, and the box it is drawn in.
pub const Cursor = struct { row: i32, col: i32, box: Box };

/// The grid the positions belong to. Another one puts the lantern out.
pub const Grid = struct { tab: u32, rows: i32, cols: i32, cell_w: f64, cell_h: f64 };

const Cell = struct { row: i32, col: i32 };

const Ember = struct {
    born_ms: i64,
    x: f64,
    y: f64,
    pull_x: f64,
    pull_y: f64,
    rise: f64,
    sway: f64,
    size: f64,
    phase: f64,
    /// The age (0..1) at which it flares, if it does.
    flare: ?f64,

    const Spot = struct { x: f64, y: f64, size: f64, alpha: f64 };

    fn alive(self: Ember, now: i64) bool {
        return now < self.born_ms + ember_life_ms;
    }

    fn spot(self: Ember, now: i64) ?Spot {
        if (now < self.born_ms or !self.alive(now)) return null;
        const age = @as(f64, @floatFromInt(now - self.born_ms)) / ember_life_ms;
        const ease = 1 - (1 - age) * (1 - age);
        const flare = if (self.flare) |at| @exp(-std.math.pow(f64, (age - at) / 0.06, 2)) else 0;
        const life = smoothstep(0, 0.15, age) * (1 - smoothstep(0.4, 1, age));
        const flicker = 0.8 + 0.2 * @sin(40 * age + std.math.tau * self.phase);
        const wobble = 0.3 * @sin(std.math.tau * (1.5 * age + self.phase));
        return .{
            .x = self.x + self.pull_x * ease + ember_drift * age * (self.sway + wobble * self.size / ember_size),
            .y = self.y + self.pull_y * ease - self.rise * ease,
            .size = self.size * (1 + 0.5 * flare) * std.math.lerp(1.0, 0.4, age),
            .alpha = std.math.clamp(std.math.lerp(ember_intensity * flicker, 1.0, flare) * life, 0, 1),
        };
    }
};

pub const State = struct {
    grid: ?Grid = null,
    now: i64 = 0,
    /// The cursor's box in this frame; null while it is hidden or unfocused.
    box: ?Box = null,
    cell: ?Cell = null,
    moved_ms: i64 = 0,
    lit_ms: ?i64 = null,
    embers: [max_embers]?Ember = @splat(null),
    next_ember: usize = 0,
    ember_tick: i64 = 0,
    prng: std.Random.DefaultPrng = .init(0),
    /// What the last frame drew on, in window coordinates.
    painted: Region = .{},

    /// Put it out, keeping what has to be repainted.
    pub fn extinguish(self: *State) void {
        self.* = .{ .prng = self.prng, .painted = self.painted };
    }

    pub fn step(self: *State, now: i64, grid: Grid, cursor: ?Cursor) void {
        if (!std.meta.eql(self.grid, @as(?Grid, grid))) self.extinguish();
        self.grid = grid;
        self.now = now;
        // Programs hide the cursor while they redraw; keep its cell for them.
        self.box = if (cursor) |shown| shown.box else null;
        const shown = cursor orelse return;
        const cell: Cell = .{ .row = shown.row, .col = shown.col };
        if (self.cell) |previous| if (!std.meta.eql(previous, cell)) {
            const typed = previous.row == cell.row and @abs(cell.col - previous.col) <= typing_cols;
            if (typed or now - self.moved_ms >= rest_ms) {
                self.lit_ms = now;
                if (!typed) self.scatter(previous, cell);
            }
            self.moved_ms = now;
        };
        self.cell = cell;
        const tick = @divFloor(now, ember_interval_ms);
        if (self.light() > 0 and tick != self.ember_tick) {
            self.ember_tick = tick;
            if (self.prng.random().float(f64) < ember_chance) self.addEmber(now, shown.box.centerX(), shown.box.centerY(), 0, 0);
        }
    }

    /// Whether anything is still to fade.
    pub fn active(self: *const State) bool {
        if (self.light() > 0) return true;
        for (self.embers) |slot| if (slot) |ember| if (ember.alive(self.now)) return true;
        return false;
    }

    /// Adds what the last frame covered and what this one will. `x` and `y`
    /// place the grid in the window.
    pub fn addDamage(self: *State, region: *Region, x: f64, y: f64) void {
        region.merge(&self.painted);
        self.painted = .{};
        const grid = self.grid orelse return;
        if (self.light() > 0) if (self.box) |box| {
            const halo = glowReach(grid);
            const reach_x = @max(tint_cols * grid.cell_w, halo);
            // Tinting covers whole rows, so a row it only touches counts.
            const reach_y = @max((tint_rows + 1) * grid.cell_h, halo);
            self.painted.add(.around(x + box.x - reach_x, y + box.y - reach_y, box.w + 2 * reach_x, box.h + 2 * reach_y));
        };
        for (self.embers) |slot| if (slot) |ember| if (ember.spot(self.now)) |spot| {
            const reach = spot.size * spot_extent;
            self.painted.add(.around(x + spot.x - reach, y + spot.y - reach, 2 * reach, 2 * reach));
        };
        region.merge(&self.painted);
    }

    /// The light's strength, 1 after a move and 0 once it has faded.
    fn light(self: *const State) f64 {
        if (self.box == null) return 0;
        const since = self.now - (self.lit_ms orelse return 0);
        return 1 - smoothstep(hold_ms, hold_ms + release_ms, @floatFromInt(since));
    }

    fn scatter(self: *State, from: Cell, to: Cell) void {
        const grid = self.grid.?;
        const from_x = (@as(f64, @floatFromInt(from.col)) + 0.5) * grid.cell_w;
        const from_y = (@as(f64, @floatFromInt(from.row)) + 0.5) * grid.cell_h;
        const to_x = (@as(f64, @floatFromInt(to.col)) + 0.5) * grid.cell_w;
        const to_y = (@as(f64, @floatFromInt(to.row)) + 0.5) * grid.cell_h;
        for (0..jump_embers) |i| {
            const along = (@as(f64, @floatFromInt(i)) + 0.5) / jump_embers;
            const eased = 1 - (1 - along) * (1 - along);
            const x = std.math.lerp(from_x, to_x, eased);
            const y = std.math.lerp(from_y, to_y, eased);
            self.addEmber(self.now + @as(i64, @intFromFloat(along * jump_ms)), x, y, (to_x - x) * jump_inertia, (to_y - y) * jump_inertia);
        }
    }

    fn addEmber(self: *State, born_ms: i64, x: f64, y: f64, pull_x: f64, pull_y: f64) void {
        const grid = self.grid.?;
        const random = self.prng.random();
        const scale = if (random.float(f64) < ember_big_chance) ember_big_size else std.math.lerp(0.8, 1.1, random.float(f64));
        self.embers[self.next_ember] = .{
            .born_ms = born_ms,
            .x = x + (random.float(f64) - 0.5) * grid.cell_w,
            .y = y - 0.3 * grid.cell_h,
            .pull_x = pull_x,
            .pull_y = pull_y,
            .rise = ember_rise * grid.cell_h * std.math.lerp(0.5, 1.0, random.float(f64)),
            .sway = (random.float(f64) - 0.5) * 2 * grid.cell_w,
            .size = ember_size * scale * grid.cell_w,
            .phase = random.float(f64),
            .flare = if (random.float(f64) < ember_flare_chance) std.math.lerp(0.25, 0.6, random.float(f64)) else null,
        };
        self.next_ember = (self.next_ember + 1) % max_embers;
    }

    /// The light on a row at `x`, falling off from the cursor's box.
    fn tintAt(self: *const State, box: Box, grid: Grid, row: i32, x: f64) f64 {
        const reach = tint_cols * grid.cell_w;
        const middle = (@as(f64, @floatFromInt(row)) + 0.5) * grid.cell_h;
        const cursor_middle = box.y + box.h - grid.cell_h / 2;
        const away_x = @max(0, @abs(x - box.centerX()) - box.w / 2);
        const away_y = @max(0, @abs(middle - cursor_middle) - grid.cell_h / 2) * reach / (tint_rows * grid.cell_h);
        const near = 1 - @min(1, std.math.hypot(away_x, away_y) / reach);
        return self.light() * @min(1, tint_intensity * near * near * near);
    }

    /// The tint for ink of `ink` on `paper` in a row, between `x0` and `x1`.
    /// Null where the light does not reach.
    pub fn tint(self: *const State, row: i32, x0: f64, x1: f64, ink: [4]f32, paper: [4]f32, color: [4]f32) ?Tint {
        const box = self.box orelse return null;
        const grid = self.grid orelse return null;
        if (self.tintAt(box, grid, row, std.math.clamp(box.centerX(), x0, x1)) < 1.0 / 255.0) return null;
        // Keep the text's own contrast, a little raised, in the cursor's hue.
        const ink_luma = luma(ink);
        const paper_luma = luma(paper);
        const raised = std.math.clamp(ink_luma + tint_contrast * (ink_luma - paper_luma), 0, 1);
        const target = if (ink_luma < paper_luma) @max(raised, @min(luma(color), paper_luma * tint_lift)) else raised;
        const gain = target / @max(luma(color), 0.001);
        var lit: [3]f64 = undefined;
        for (&lit, color[0..3]) |*channel, value| channel.* = std.math.clamp(value * gain, 0, 1);
        return .{ .state = self, .box = box, .grid = grid, .row = row, .lit = lit };
    }

    /// The halo, drawn under the cursor.
    pub fn paintGlow(self: *const State, cr: *c.cairo_t, x: f64, y: f64, color: [4]f32) void {
        const strength = self.light();
        if (strength <= 0) return;
        const box = self.box orelse return;
        const grid = self.grid orelse return;
        const reach = glowReach(grid);
        if (!shell.clipTouches(cr, .{ .x = @floatCast(x + box.x - reach), .y = @floatCast(y + box.y - reach), .w = @floatCast(box.w + 2 * reach), .h = @floatCast(box.h + 2 * reach) })) return;
        const density: f64 = shell.scaleOf(cr);
        var left = x + box.x;
        var top = y + box.y;
        c.cairo_user_to_device(cr, &left, &top);
        const x0 = @floor(left - reach * density);
        const y0 = @floor(top - reach * density);
        const w: i32 = @intFromFloat(@ceil((box.w + 2 * reach) * density) + 1);
        const h: i32 = @intFromFloat(@ceil((box.h + 2 * reach) * density) + 1);
        if (w <= 0 or h <= 0 or w > 4096 or h > 4096) return;
        const pixels = gpa.alloc(u32, @intCast(w * h)) catch return;
        defer gpa.free(pixels);

        const breath_at = @as(f64, @floatFromInt(@mod(self.now, glow_breath_ms))) / glow_breath_ms;
        const breath = 0.5 - 0.5 * @cos(std.math.tau * breath_at);
        const peak: f32 = @floatCast(glow_intensity * std.math.lerp(glow_breath_min, 1.0, breath) * strength);
        const falloff: f32 = @floatCast(glow_radius * grid.cell_w * density * std.math.lerp(0.6, 1.0, breath));
        const half_w: f32 = @floatCast(box.w * density / 2);
        const half_h: f32 = @floatCast(box.h * density / 2);
        const center_x: f32 = @floatCast(left - x0 + box.w * density / 2);
        const center_y: f32 = @floatCast(top - y0 + box.h * density / 2);
        for (0..@intCast(h)) |row| {
            const away_y = @max(0, @abs(@as(f32, @floatFromInt(row)) + 0.5 - center_y) - half_h);
            for (pixels[row * @as(usize, @intCast(w)) ..][0..@intCast(w)], 0..) |*pixel, column| {
                const away_x = @max(0, @abs(@as(f32, @floatFromInt(column)) + 0.5 - center_x) - half_w);
                const alpha = peak * @exp(-@sqrt(away_x * away_x + away_y * away_y) / falloff);
                pixel.* = (@as(u32, channelByte(alpha)) << 24) | (@as(u32, channelByte(alpha * color[0])) << 16) |
                    (@as(u32, channelByte(alpha * color[1])) << 8) | channelByte(alpha * color[2]);
            }
        }
        const surface = c.cairo_image_surface_create_for_data(@ptrCast(pixels.ptr), c.CAIRO_FORMAT_ARGB32, w, h, w * 4) orelse return;
        defer c.cairo_surface_destroy(surface);
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        c.cairo_identity_matrix(cr);
        c.cairo_set_source_surface(cr, surface, x0, y0);
        c.cairo_paint(cr);
    }

    /// The embers, drawn over the cursor.
    pub fn paintEmbers(self: *const State, cr: *c.cairo_t, x: f64, y: f64, color: [4]f32) void {
        for (self.embers) |slot| {
            const spot = (slot orelse continue).spot(self.now) orelse continue;
            const reach = spot.size * spot_extent;
            const pattern = c.cairo_pattern_create_radial(x + spot.x, y + spot.y, 0, x + spot.x, y + spot.y, reach) orelse continue;
            defer c.cairo_pattern_destroy(pattern);
            const stops = 6;
            for (0..stops + 1) |i| {
                const at = @as(f64, @floatFromInt(i)) / stops;
                const alpha = if (i == stops) 0 else spot.alpha * @exp(-at * at * spot_extent * spot_extent);
                c.cairo_pattern_add_color_stop_rgba(pattern, at, color[0], color[1], color[2], alpha);
            }
            c.cairo_set_source(cr, pattern);
            c.cairo_rectangle(cr, x + spot.x - reach, y + spot.y - reach, 2 * reach, 2 * reach);
            c.cairo_fill(cr);
        }
    }
};

/// Recolors what is drawn between `begin` and `end`, and only that: the
/// ink's own coverage masks the light.
pub const Tint = struct {
    state: *const State,
    box: Box,
    grid: Grid,
    row: i32,
    lit: [3]f64,

    /// The caller has clipped to the run, which bounds the group.
    pub fn begin(_: Tint, cr: *c.cairo_t) void {
        c.cairo_push_group(cr);
    }

    /// `x` is the grid's left edge.
    pub fn end(self: Tint, cr: *c.cairo_t, x: f64) void {
        const reach = tint_cols * self.grid.cell_w;
        const left = self.box.x - reach;
        const width = self.box.w + 2 * reach;
        if (c.cairo_pattern_create_linear(x + left, 0, x + left + width, 0)) |pattern| {
            defer c.cairo_pattern_destroy(pattern);
            for (0..tint_stops + 1) |i| {
                const at = @as(f64, @floatFromInt(i)) / tint_stops;
                c.cairo_pattern_add_color_stop_rgba(pattern, at, self.lit[0], self.lit[1], self.lit[2], self.state.tintAt(self.box, self.grid, self.row, left + at * width));
            }
            c.cairo_set_operator(cr, c.CAIRO_OPERATOR_ATOP);
            c.cairo_set_source(cr, pattern);
            c.cairo_paint(cr);
        }
        c.cairo_pop_group_to_source(cr);
        c.cairo_paint(cr);
    }
};

/// Where the halo drops below one step of an 8-bit channel.
fn glowReach(grid: Grid) f64 {
    return glow_radius * grid.cell_w * @log(glow_intensity * 255.0);
}

fn smoothstep(from: f64, to: f64, value: f64) f64 {
    const t = std.math.clamp((value - from) / (to - from), 0, 1);
    return t * t * (3 - 2 * t);
}

fn luma(color: [4]f32) f64 {
    return 0.2126 * @as(f64, color[0]) + 0.7152 * @as(f64, color[1]) + 0.0722 * @as(f64, color[2]);
}

fn channelByte(value: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
}
