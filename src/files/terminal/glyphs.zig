//! Box drawing (U+2500–257F), block elements and shades (U+2580–259F),
//! braille (U+2800–28FF) and Powerline separators (U+E0B0–E0BF) drawn as
//! shapes instead of font glyphs, the way foot and kitty do: they fill the
//! cell exactly and join their neighbours at any font, size and scale.
//! Work happens in device pixels on the cell's snapped edges (rounded as
//! `ui.cairo.pixelRect` rounds the cell background), and line thickness
//! comes from the unrounded cell width, which every cell shares, so lines
//! meet across cells without seams or jogs.
const c = @import("c_gfx");

pub fn handles(cp: u32) bool {
    return (cp >= 0x2500 and cp <= 0x259f) or (cp >= 0x2800 and cp <= 0x28ff) or (cp >= 0xe0b0 and cp <= 0xe0bf);
}

/// Draws `cp` over the cell [x0, x1) × [y0, y1) (user space) in `color`.
/// False when the font should draw the codepoint instead.
pub fn draw(cr: *c.cairo_t, cp: u32, x0: f64, y0: f64, x1: f64, y1: f64, color: [4]f32) bool {
    if (!handles(cp)) return false;
    const cell = Cell.fromUser(cr, x0, y0, x1, y1);
    if (cell.r <= cell.l or cell.b <= cell.t) return true;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_identity_matrix(cr);
    c.cairo_rectangle(cr, cell.l, cell.t, cell.r - cell.l, cell.b - cell.t);
    c.cairo_clip(cr);
    c.cairo_new_path(cr);
    c.cairo_set_source_rgba(cr, color[0], color[1], color[2], color[3]);
    switch (cp) {
        0x2500...0x257f => lines(cr, cell, cp),
        0x2580...0x259f => blocks(cr, cell, cp, color),
        0x2800...0x28ff => braille(cr, cell, @intCast(cp - 0x2800)),
        else => powerline(cr, cell, cp),
    }
    return true;
}

const Cell = struct {
    l: f64,
    t: f64,
    r: f64,
    b: f64,
    /// A light line's thickness; heavy is twice that, and a double line is
    /// two light lines one light line apart.
    light: f64,

    fn fromUser(cr: *c.cairo_t, x0: f64, y0: f64, x1: f64, y1: f64) Cell {
        var ax = x0;
        var ay = y0;
        var bx = x1;
        var by = y1;
        c.cairo_user_to_device(cr, &ax, &ay);
        c.cairo_user_to_device(cr, &bx, &by);
        return .{ .l = @round(ax), .t = @round(ay), .r = @round(bx), .b = @round(by), .light = @max(1, @round(@abs(bx - ax) / 8)) };
    }
};

fn box(cr: *c.cairo_t, x0: f64, y0: f64, x1: f64, y1: f64) void {
    if (x1 > x0 and y1 > y0) c.cairo_rectangle(cr, x0, y0, x1 - x0, y1 - y0);
}

const Weight = enum(u2) { none, light, heavy, double };

/// Arms of U+2500–257F as up, right, down, left: 0 none, 1 light, 2 heavy,
/// 3 double. Dashes, arcs and diagonals are drawn by their own code.
const arm_table = [128]*const [4]u8{
    "0101", "0202", "1010", "2020", "0101", "0202", "1010", "2020", // ─━│┃┄┅┆┇
    "0101", "0202", "1010", "2020", "0110", "0210", "0120", "0220", // ┈┉┊┋┌┍┎┏
    "0011", "0012", "0021", "0022", "1100", "1200", "2100", "2200", // ┐┑┒┓└┕┖┗
    "1001", "1002", "2001", "2002", "1110", "1210", "2110", "1120", // ┘┙┚┛├┝┞┟
    "2120", "2210", "1220", "2220", "1011", "1012", "2011", "1021", // ┠┡┢┣┤┥┦┧
    "2021", "2012", "1022", "2022", "0111", "0112", "0211", "0212", // ┨┩┪┫┬┭┮┯
    "0121", "0122", "0221", "0222", "1101", "1102", "1201", "1202", // ┰┱┲┳┴┵┶┷
    "2101", "2102", "2201", "2202", "1111", "1112", "1211", "1212", // ┸┹┺┻┼┽┾┿
    "2111", "1121", "2121", "2112", "2211", "1122", "1221", "2212", // ╀╁╂╃╄╅╆╇
    "1222", "2122", "2221", "2222", "0101", "0202", "1010", "2020", // ╈╉╊╋╌╍╎╏
    "0303", "3030", "0310", "0130", "0330", "0013", "0031", "0033", // ═║╒╓╔╕╖╗
    "1300", "3100", "3300", "1003", "3001", "3003", "1310", "3130", // ╘╙╚╛╜╝╞╟
    "3330", "1013", "3031", "3033", "0313", "0131", "0333", "1303", // ╠╡╢╣╤╥╦╧
    "3101", "3303", "1313", "3131", "3333", "0110", "0011", "1001", // ╨╩╪╫╬╭╮╯
    "1100", "0000", "0000", "0000", "0001", "1000", "0100", "0010", // ╰╱╲╳╴╵╶╷
    "0002", "2000", "0200", "0020", "0201", "1020", "0102", "2010", // ╸╹╺╻╼╽╾╿
};

fn thickness(weight: Weight, light: f64) f64 {
    return switch (weight) {
        .light => light,
        .heavy => 2 * light,
        else => 0,
    };
}

/// One direction of a glyph: the arms running along it (before and after the
/// centre) and the arms across it, which decide where those arms stop.
const Axis = struct {
    cell: Cell,
    vertical: bool,

    fn start(axis: Axis) f64 {
        return if (axis.vertical) axis.cell.t else axis.cell.l;
    }
    fn end(axis: Axis) f64 {
        return if (axis.vertical) axis.cell.b else axis.cell.r;
    }
    /// Where a line `thick` wide running along this axis sits across it.
    fn line(axis: Axis, thick: f64) f64 {
        const from = if (axis.vertical) axis.cell.l else axis.cell.t;
        const to = if (axis.vertical) axis.cell.r else axis.cell.b;
        return from + @floor((to - from - thick) / 2);
    }
    /// Where a line `thick` wide running across this axis sits along it.
    fn across(axis: Axis, thick: f64) f64 {
        return axis.start() + @floor((axis.end() - axis.start() - thick) / 2);
    }
    fn rect(axis: Axis, cr: *c.cairo_t, from: f64, to: f64, at: f64, thick: f64) void {
        if (axis.vertical) box(cr, at, from, at + thick, to) else box(cr, from, at, to, at + thick);
    }
};

/// The arms along `axis`. An arm runs from the cell edge to the line across
/// it, covering that line: to the nearer line of a double one at an inner
/// corner, the farther at an outer corner, and through a double line it
/// crosses unless the double runs on and nothing continues past it.
fn arms(cr: *c.cairo_t, axis: Axis, before: Weight, after: Weight, side_a: Weight, side_b: Weight) void {
    const t = axis.cell.light;
    const across_double = side_a == .double or side_b == .double;
    const across_single = @max(thickness(side_a, t), thickness(side_b, t));
    const near = axis.across(3 * t);
    const far = near + 2 * t;
    const plain = if (across_single > 0) axis.across(across_single) else axis.across(t);
    const plain_thick = if (across_single > 0) across_single else t;
    for ([2]Weight{ before, after }, [2]Weight{ after, before }, [2]bool{ true, false }) |arm, opposite, first| {
        if (arm == .none) continue;
        if (arm == .double) {
            const a = axis.line(3 * t);
            for ([2]f64{ a, a + 2 * t }, [2]Weight{ side_a, side_b }, [2]Weight{ side_b, side_a }) |at, same, other| {
                const meet = if (same == .double) (if (first) near else far) else if (other == .double) (if (first) far else near) else plain;
                const meet_thick = if (across_double) t else plain_thick;
                span(cr, axis, first, meet, meet_thick, at, t);
            }
        } else {
            const thick = thickness(arm, t);
            if (across_double) {
                const near_only = side_a == .double and side_b == .double and opposite == .none;
                const meet = if (near_only == first) near else far;
                span(cr, axis, first, meet, t, axis.line(thick), thick);
            } else if (across_single > 0) {
                span(cr, axis, first, plain, plain_thick, axis.line(thick), thick);
            } else {
                span(cr, axis, first, axis.across(thick), thick, axis.line(thick), thick);
            }
        }
    }
}

fn span(cr: *c.cairo_t, axis: Axis, first: bool, meet: f64, meet_thick: f64, at: f64, thick: f64) void {
    if (first) axis.rect(cr, axis.start(), meet + meet_thick, at, thick) else axis.rect(cr, meet, axis.end(), at, thick);
}

fn dashes(cr: *c.cairo_t, axis: Axis, weight: Weight, count: u32) void {
    const thick = thickness(weight, axis.cell.light);
    const at = axis.line(thick);
    const length = axis.end() - axis.start();
    const n: f64 = @floatFromInt(count);
    for (0..count) |i| {
        const k: f64 = @floatFromInt(i);
        const from = axis.start() + @round(length * k / n);
        const to = axis.start() + @round(length * (k + 1) / n);
        const gap = @max(1, @floor((to - from) / 3));
        axis.rect(cr, from + @floor(gap / 2), to - @ceil(gap / 2), at, thick);
    }
}

fn lines(cr: *c.cairo_t, cell: Cell, cp: u32) void {
    const code = arm_table[cp - 0x2500];
    const up: Weight = @enumFromInt(code[0] - '0');
    const right: Weight = @enumFromInt(code[1] - '0');
    const down: Weight = @enumFromInt(code[2] - '0');
    const left: Weight = @enumFromInt(code[3] - '0');
    const horizontal: Axis = .{ .cell = cell, .vertical = false };
    const vertical: Axis = .{ .cell = cell, .vertical = true };
    switch (cp) {
        0x2504...0x250b, 0x254c...0x254f => {
            const count: u32 = if (cp >= 0x254c) 2 else if (cp >= 0x2508) 4 else 3;
            if (left != .none) dashes(cr, horizontal, left, count) else dashes(cr, vertical, up, count);
            c.cairo_fill(cr);
        },
        0x256d...0x2570 => {
            const dx: f64 = if (right != .none) 1 else -1;
            const dy: f64 = if (down != .none) 1 else -1;
            arc(cr, cell, horizontal, dx, dy);
        },
        0x2571...0x2573 => {
            c.cairo_set_line_width(cr, cell.light);
            if (cp != 0x2572) {
                c.cairo_move_to(cr, cell.r, cell.t);
                c.cairo_line_to(cr, cell.l, cell.b);
            }
            if (cp != 0x2571) {
                c.cairo_move_to(cr, cell.l, cell.t);
                c.cairo_line_to(cr, cell.r, cell.b);
            }
            c.cairo_stroke(cr);
        },
        else => {
            arms(cr, horizontal, left, right, up, down);
            arms(cr, vertical, up, down, left, right);
            c.cairo_fill(cr);
        },
    }
}

/// A rounded corner: straight from the edges along the light lines' centres,
/// bending through a quarter circle as wide as the narrower half of the cell.
fn arc(cr: *c.cairo_t, cell: Cell, horizontal: Axis, dx: f64, dy: f64) void {
    const t = cell.light;
    const xc = horizontal.across(t) + t / 2;
    const yc = horizontal.line(t) + t / 2;
    const ex = if (dx > 0) cell.r else cell.l;
    const ey = if (dy > 0) cell.b else cell.t;
    const r = @min(@abs(ex - xc), @abs(ey - yc));
    const k = 1 - 0.5523; // Bézier handles for a quarter circle
    c.cairo_set_line_width(cr, t);
    c.cairo_move_to(cr, xc, ey);
    c.cairo_line_to(cr, xc, yc + dy * r);
    c.cairo_curve_to(cr, xc, yc + dy * r * k, xc + dx * r * k, yc, xc + dx * r, yc);
    c.cairo_line_to(cr, ex, yc);
    c.cairo_stroke(cr);
}

fn blocks(cr: *c.cairo_t, cell: Cell, cp: u32, color: [4]f32) void {
    const w = cell.r - cell.l;
    const h = cell.b - cell.t;
    const ex = struct {
        fn at(cl: Cell, width: f64, k: f64) f64 {
            return cl.l + @round(width * k / 8);
        }
    }.at;
    const ey = struct {
        fn at(cl: Cell, height: f64, k: f64) f64 {
            return cl.t + @round(height * k / 8);
        }
    }.at;
    switch (cp) {
        0x2580 => box(cr, cell.l, cell.t, cell.r, ey(cell, h, 4)),
        0x2581...0x2588 => box(cr, cell.l, ey(cell, h, @floatFromInt(8 - (cp - 0x2580))), cell.r, cell.b),
        0x2589...0x258f => box(cr, cell.l, cell.t, ex(cell, w, @floatFromInt(0x2590 - cp)), cell.b),
        0x2590 => box(cr, ex(cell, w, 4), cell.t, cell.r, cell.b),
        0x2591...0x2593 => {
            c.cairo_set_source_rgba(cr, color[0], color[1], color[2], color[3] * @as(f32, @floatFromInt(cp - 0x2590)) / 4);
            box(cr, cell.l, cell.t, cell.r, cell.b);
        },
        0x2594 => box(cr, cell.l, cell.t, cell.r, ey(cell, h, 1)),
        0x2595 => box(cr, ex(cell, w, 7), cell.t, cell.r, cell.b),
        else => {
            // Quadrants: upper left 1, upper right 2, lower left 4, lower right 8.
            const quadrants = [10]u4{ 4, 8, 1, 13, 9, 7, 11, 2, 6, 14 };
            const set = quadrants[cp - 0x2596];
            const mx = ex(cell, w, 4);
            const my = ey(cell, h, 4);
            if (set & 1 != 0) box(cr, cell.l, cell.t, mx, my);
            if (set & 2 != 0) box(cr, mx, cell.t, cell.r, my);
            if (set & 4 != 0) box(cr, cell.l, my, mx, cell.b);
            if (set & 8 != 0) box(cr, mx, my, cell.r, cell.b);
        },
    }
    c.cairo_fill(cr);
}

/// Eight dots in two columns of four; bit i is dot i + 1 of the Unicode
/// pattern, numbered down the left column (1-3), the right (4-6), then the
/// bottom row (7, 8).
fn braille(cr: *c.cairo_t, cell: Cell, bits: u8) void {
    const w = cell.r - cell.l;
    const h = cell.b - cell.t;
    const size = @max(1, @round(@min(w / 4, h / 8)));
    const places = [8][2]f64{ .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 1, 0 }, .{ 1, 1 }, .{ 1, 2 }, .{ 0, 3 }, .{ 1, 3 } };
    for (places, 0..) |place, i| {
        if (bits >> @intCast(i) & 1 == 0) continue;
        const x = @round(cell.l + w * (1 + 2 * place[0]) / 4 - size / 2);
        const y = @round(cell.t + h * (1 + 2 * place[1]) / 8 - size / 2);
        box(cr, x, y, x + size, y + size);
    }
    c.cairo_fill(cr);
}

fn powerline(cr: *c.cairo_t, cell: Cell, cp: u32) void {
    const l = cell.l;
    const t = cell.t;
    const r = cell.r;
    const b = cell.b;
    const mid = (t + b) / 2;
    const thin = cell.light;
    const k = 0.5523;
    switch (cp) {
        // Arrows: solid, then the thin chevron.
        0xe0b0, 0xe0b2 => {
            const tip = if (cp == 0xe0b0) r else l;
            const base = if (cp == 0xe0b0) l else r;
            c.cairo_move_to(cr, base, t);
            c.cairo_line_to(cr, tip, mid);
            c.cairo_line_to(cr, base, b);
            c.cairo_close_path(cr);
            c.cairo_fill(cr);
        },
        0xe0b1, 0xe0b3 => {
            const tip = if (cp == 0xe0b1) r - thin / 2 else l + thin / 2;
            const base = if (cp == 0xe0b1) l else r;
            c.cairo_set_line_width(cr, thin);
            c.cairo_move_to(cr, base, t);
            c.cairo_line_to(cr, tip, mid);
            c.cairo_line_to(cr, base, b);
            c.cairo_stroke(cr);
        },
        // Half circles bulging right (E0B4/5) or left (E0B6/7).
        0xe0b4...0xe0b7 => {
            const right = cp <= 0xe0b5;
            const solid = cp == 0xe0b4 or cp == 0xe0b6;
            const base = if (right) l else r;
            const inset = if (solid) 0 else thin / 2;
            const tip = if (right) r - inset else l + inset;
            const reach = tip - base;
            c.cairo_move_to(cr, base, t);
            c.cairo_curve_to(cr, base + reach * k, t, tip, mid - (mid - t) * k, tip, mid);
            c.cairo_curve_to(cr, tip, mid + (b - mid) * k, base + reach * k, b, base, b);
            if (solid) {
                c.cairo_close_path(cr);
                c.cairo_fill(cr);
            } else {
                c.cairo_set_line_width(cr, thin);
                c.cairo_stroke(cr);
            }
        },
        // Corner triangles: lower left, lower right, upper left, upper right.
        0xe0b8, 0xe0ba, 0xe0bc, 0xe0be => {
            const corners: [3][2]f64 = switch (cp) {
                0xe0b8 => .{ .{ l, t }, .{ r, b }, .{ l, b } },
                0xe0ba => .{ .{ r, t }, .{ r, b }, .{ l, b } },
                0xe0bc => .{ .{ l, t }, .{ r, t }, .{ l, b } },
                else => .{ .{ l, t }, .{ r, t }, .{ r, b } },
            };
            c.cairo_move_to(cr, corners[0][0], corners[0][1]);
            c.cairo_line_to(cr, corners[1][0], corners[1][1]);
            c.cairo_line_to(cr, corners[2][0], corners[2][1]);
            c.cairo_close_path(cr);
            c.cairo_fill(cr);
        },
        // Slash separators: backslash (E0B9, E0BF), forward slash (E0BB, E0BD).
        else => {
            c.cairo_set_line_width(cr, thin);
            if (cp == 0xe0b9 or cp == 0xe0bf) {
                c.cairo_move_to(cr, l, t);
                c.cairo_line_to(cr, r, b);
            } else {
                c.cairo_move_to(cr, r, t);
                c.cairo_line_to(cr, l, b);
            }
            c.cairo_stroke(cr);
        },
    }
}
