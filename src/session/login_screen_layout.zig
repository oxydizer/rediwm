//! Classic login/lock screen geometry and hit rectangles, independent of a compositor.
//! The host owns output selection, focus, state, authentication and activation.
//! The field widget supplies its real trailing slot; the model never reads secrets.
const std = @import("std");

pub fn Geometry(comptime Rect: type, comptime controls_width: f32) type {
    return struct {
        const Self = @This();
        s: f32,
        w: f32,
        h: f32,
        left: f32,
        top: f32,
        pub fn init(w: f32, h: f32) Self {
            // ui_scale trims the whole panel (fonts, field, button) down from the
            // 600x900 design canvas's 1:1 cap — full size read as oversized on
            // typical outputs.
            const ui_scale: f32 = 0.85;
            const scale = @min(1, @min(w / 600, h / 900)) * ui_scale;
            return .{ .w = w, .h = h, .s = scale, .left = (w - 390 * scale) / 2, .top = (h - 670 * scale) / 2 - 20 * scale };
        }

        /// The password field in design units: draw through `Renderer.zoomed(s)`.
        pub fn field(geo: Self) Rect {
            return .{ .x = geo.left / geo.s, .y = geo.top / geo.s + 430, .w = 390, .h = 56 };
        }

        /// Power (0) and Restart (1), bottom right, in the same units.
        pub fn powerAction(geo: Self, i: usize) Rect {
            const center = geo.w / geo.s - 170 + @as(f32, @floatFromInt(i)) * 100;
            return .{ .x = center - 45, .y = geo.h / geo.s - 96, .w = 90, .h = 76 };
        }

        /// The volume/brightness block of `block_h` design units, centered on the
        /// power buttons' band and horizontally on the screen, in whole layout
        /// pixels output-local. It never reaches the power buttons: the canvas is
        /// at least 705 design units wide, they start 215 from its right edge.
        pub fn controlsBox(geo: Self, block_h: f32) struct { x: i32, y: i32, w: i32, h: i32 } {
            const x = (geo.w / geo.s - controls_width) / 2;
            const y = geo.h / geo.s - 58 - block_h / 2;
            return .{
                .x = @intFromFloat(@round(x * geo.s)),
                .y = @intFromFloat(@round(y * geo.s)),
                .w = @intFromFloat(@ceil(controls_width * geo.s)),
                .h = @intFromFloat(@ceil(block_h * geo.s)),
            };
        }

        /// The keyboard layout button, bottom left, in the same units (the
        /// greeter's session chooser sits there instead).
        pub fn layoutButton(geo: Self) Rect {
            return .{ .x = 30, .y = geo.h / geo.s - 96, .w = 90, .h = 76 };
        }

        /// The Unlock / Log In button, in the same units.
        pub fn submit(geo: Self) Rect {
            return .{ .x = geo.left / geo.s, .y = geo.top / geo.s + 508, .w = 390, .h = 52 };
        }

        /// Ordered field/submit target, using the exact trailing slot supplied
        /// by the shared field widget. Coordinates are output-local logical pixels.
        pub fn fieldHit(geo: Self, px: f32, py: f32, eye_x: f32) ?u8 {
            const dx = px / geo.s;
            const dy = py / geo.s;
            const box = geo.field();
            if (dx >= box.x and dx <= box.x + box.w and dy >= box.y and dy <= box.y + box.h)
                return if (dx >= eye_x) 1 else 0;
            const submit_box = geo.submit();
            if (dx >= submit_box.x and dx <= submit_box.x + submit_box.w and dy >= submit_box.y and dy <= submit_box.y + submit_box.h)
                return 2;
            return null;
        }

        pub fn accountHit(geo: Self, px: f32, py: f32, users: usize) ?isize {
            const row_y = geo.top + 214 * geo.s;
            const center_x = geo.w / 2;
            if (users > 1 and py >= row_y and py <= row_y + 120 * geo.s) {
                if (px >= center_x - 150 * geo.s and px <= center_x - 70 * geo.s) return -1;
                if (px >= center_x + 70 * geo.s and px <= center_x + 150 * geo.s) return 1;
            }
            return null;
        }

        pub fn sessionHit(geo: Self, px: f32, py: f32, sessions: usize) bool {
            return sessions > 1 and py >= geo.h - 100 * geo.s and py <= geo.h - 20 * geo.s and px <= 320 * geo.s;
        }

        pub fn layoutHit(geo: Self, px: f32, py: f32) bool {
            const dx = px / geo.s;
            const dy = py / geo.s;
            const button = geo.layoutButton();
            return dx >= button.x and dx <= button.x + button.w and dy >= button.y and dy <= button.y + button.h;
        }

        pub fn powerHit(geo: Self, px: f32, py: f32) ?u8 {
            if (py >= geo.h - 100 * geo.s and py <= geo.h - 20 * geo.s) {
                if (px >= geo.w - 220 * geo.s and px < geo.w - 120 * geo.s) return 3;
                if (px >= geo.w - 120 * geo.s and px < geo.w - 20 * geo.s) return 4;
            }
            return null;
        }
    };
}

pub fn fieldOptions(comptime Options: type) Options {
    return .{ .size = .lg, .secret_dots = .{ .diameter = 0.46, .pitch = 1.05 }, .trailing = .reveal };
}

// Test-only reference copied from the original Classic geometry (19b8d6dc).
const TestRect = struct { x: f32, y: f32, w: f32, h: f32 };
const Classic = struct {
    s: f32,
    w: f32,
    h: f32,
    left: f32,
    top: f32,
    pub fn init(w: f32, h: f32) Classic {
        // ui_scale trims the whole panel (fonts, field, button) down from the
        // 600x900 design canvas's 1:1 cap — full size read as oversized on
        // typical outputs.
        const ui_scale: f32 = 0.85;
        const scale = @min(1, @min(w / 600, h / 900)) * ui_scale;
        return .{ .w = w, .h = h, .s = scale, .left = (w - 390 * scale) / 2, .top = (h - 670 * scale) / 2 - 20 * scale };
    }

    /// The password field in design units: draw through `Renderer.zoomed(s)`.
    pub fn field(geo: Classic) TestRect {
        return .{ .x = geo.left / geo.s, .y = geo.top / geo.s + 430, .w = 390, .h = 56 };
    }

    /// Power (0) and Restart (1), bottom right, in the same units.
    pub fn powerAction(geo: Classic, i: usize) TestRect {
        const center = geo.w / geo.s - 170 + @as(f32, @floatFromInt(i)) * 100;
        return .{ .x = center - 45, .y = geo.h / geo.s - 96, .w = 90, .h = 76 };
    }

    /// The volume/brightness block of `block_h` design units, centered on the
    /// power buttons' band and horizontally on the screen, in whole layout
    /// pixels output-local. It never reaches the power buttons: the canvas is
    /// at least 705 design units wide, they start 215 from its right edge.
    pub fn controlsBox(geo: Classic, block_h: f32) struct { x: i32, y: i32, w: i32, h: i32 } {
        const x = (geo.w / geo.s - 260) / 2;
        const y = geo.h / geo.s - 58 - block_h / 2;
        return .{
            .x = @intFromFloat(@round(x * geo.s)),
            .y = @intFromFloat(@round(y * geo.s)),
            .w = @intFromFloat(@ceil(260 * geo.s)),
            .h = @intFromFloat(@ceil(block_h * geo.s)),
        };
    }

    /// The keyboard layout button, bottom left, in the same units (the
    /// greeter's session chooser sits there instead).
    pub fn layoutButton(geo: Classic) TestRect {
        return .{ .x = 30, .y = geo.h / geo.s - 96, .w = 90, .h = 76 };
    }

    /// The Unlock / Log In button, in the same units.
    pub fn submit(geo: Classic) TestRect {
        return .{ .x = geo.left / geo.s, .y = geo.top / geo.s + 508, .w = 390, .h = 52 };
    }
};

const Hits = struct { field: ?u8 = null, account: ?isize = null, session: bool = false, layout: bool = false, power: ?u8 = null };

fn classicHits(geo: Classic, px: f32, py: f32, eye_x: f32, users: usize, sessions: usize) Hits {
    var result: Hits = .{};
    const dx = px / geo.s;
    const dy = py / geo.s;
    const box = geo.field();
    if (dx >= box.x and dx <= box.x + box.w and dy >= box.y and dy <= box.y + box.h) {
        result.field = if (dx >= eye_x) 1 else 0;
    } else {
        const submit_box = geo.submit();
        if (dx >= submit_box.x and dx <= submit_box.x + submit_box.w and dy >= submit_box.y and dy <= submit_box.y + submit_box.h) result.field = 2;
    }
    const row_y = geo.top + 214 * geo.s;
    const center_x = geo.w / 2;
    if (users > 1 and py >= row_y and py <= row_y + 120 * geo.s) {
        if (px >= center_x - 150 * geo.s and px <= center_x - 70 * geo.s) result.account = -1 else if (px >= center_x + 70 * geo.s and px <= center_x + 150 * geo.s) result.account = 1;
    }
    result.session = sessions > 1 and py >= geo.h - 100 * geo.s and py <= geo.h - 20 * geo.s and px <= 320 * geo.s;
    const button = geo.layoutButton();
    result.layout = dx >= button.x and dx <= button.x + button.w and dy >= button.y and dy <= button.y + button.h;
    if (py >= geo.h - 100 * geo.s and py <= geo.h - 20 * geo.s) {
        if (px >= geo.w - 220 * geo.s and px < geo.w - 120 * geo.s) result.power = 3 else if (px >= geo.w - 120 * geo.s and px < geo.w - 20 * geo.s) result.power = 4;
    }
    return result;
}

test "login geometry and hit boundaries match Classic across scales and choices" {
    const G = Geometry(TestRect, 260);
    for ([_][2]f32{ .{ 1920, 1200 }, .{ 1536, 960 }, .{ 1280, 800 }, .{ 640, 360 }, .{ 360, 640 }, .{ 2560.5, 1440.25 } }) |dim| {
        const old = Classic.init(dim[0], dim[1]);
        const geo = G.init(dim[0], dim[1]);
        try std.testing.expectEqual(old.s, geo.s);
        try std.testing.expectEqual(old.left, geo.left);
        try std.testing.expectEqual(old.top, geo.top);
        try std.testing.expectEqual(old.field(), geo.field());
        try std.testing.expectEqual(old.submit(), geo.submit());
        try std.testing.expectEqual(old.layoutButton(), geo.layoutButton());
        for (0..2) |i| try std.testing.expectEqual(old.powerAction(i), geo.powerAction(i));
        for ([_]f32{ 40, 76, 120 }) |height| {
            const a = old.controlsBox(height);
            const b = geo.controlsBox(height);
            try std.testing.expectEqual(a.x, b.x);
            try std.testing.expectEqual(a.y, b.y);
            try std.testing.expectEqual(a.w, b.w);
            try std.testing.expectEqual(a.h, b.h);
        }
        const eye = old.field().x + 350;
        const field = old.field();
        const submit = old.submit();
        const layout = old.layoutButton();
        const xs = [_]f32{ 0, field.x * old.s, eye * old.s, (field.x + field.w) * old.s, old.w / 2 - 150 * old.s, old.w / 2 - 70 * old.s, old.w / 2 + 70 * old.s, old.w / 2 + 150 * old.s, 320 * old.s, layout.x * old.s, (layout.x + layout.w) * old.s, old.w - 220 * old.s, old.w - 120 * old.s, old.w - 20 * old.s, old.w };
        const ys = [_]f32{ 0, field.y * old.s, (field.y + field.h) * old.s, submit.y * old.s, (submit.y + submit.h) * old.s, old.top + 214 * old.s, old.top + 334 * old.s, old.h - 100 * old.s, old.h - 20 * old.s, layout.y * old.s, (layout.y + layout.h) * old.s, old.h };
        for (xs) |x| for (ys) |y| for ([_]f32{ -0.001, 0, 0.001 }) |ox| for ([_]f32{ -0.001, 0, 0.001 }) |oy| {
            const px = x + ox;
            const py = y + oy;
            for ([_]usize{ 1, 2 }) |users| for ([_]usize{ 1, 2 }) |sessions| {
                const expected = classicHits(old, px, py, eye, users, sessions);
                const actual: Hits = .{
                    .field = geo.fieldHit(px, py, eye),
                    .account = geo.accountHit(px, py, users),
                    .session = geo.sessionHit(px, py, sessions),
                    .layout = geo.layoutHit(px, py),
                    .power = geo.powerHit(px, py),
                };
                try std.testing.expectEqual(expected, actual);
            };
        };
    }
}

test "field configuration keeps secret dots and the reveal accessory" {
    const Options = struct {
        size: enum { md, lg } = .md,
        secret_dots: ?struct { diameter: f32, pitch: f32 } = null,
        trailing: enum { none, reveal, accessory } = .none,
    };
    const options = fieldOptions(Options);
    try std.testing.expect(options.size == .lg and options.trailing == .reveal);
    try std.testing.expectEqual(@as(f32, 0.46), options.secret_dots.?.diameter);
    try std.testing.expectEqual(@as(f32, 1.05), options.secret_dots.?.pitch);
}
