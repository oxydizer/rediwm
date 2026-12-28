//! How Clint's shell menus come and go: Classic's slide and fade
//! (`panel_slide`), as an offset and a fade of the finished picture. The
//! shell asks for a sample whenever the display shows a new frame.
const std = @import("std");
const ui = @import("ui");
const geometry = @import("../popup_geometry.zig");
const Bar = @import("native.zig");
const Box = Bar.Box;
const Menu = Bar.Menu;
const Position = @import("config").types.TaskbarPosition;
const Slide = @This();

anim: ui.anim.Anim = .{},
menu: Menu = .none,
/// The menu is closed; its last picture is on its way out.
leaving: bool = false,
box: Box = .{},
tip: Box = .{},

pub const Frame = struct {
    box: Box,
    tip: Box,
    offset: [2]i32 = .{ 0, 0 },
    fade: f32 = 0,
    retained: bool = false,
};

/// Classic's other menus appear at once.
fn slides(menu: Menu) bool {
    return switch (menu) {
        .battery, .volume, .calendar, .network, .transfers, .start, .emoji, .power_menu => true,
        else => false,
    };
}

/// Classic takes the taskbar's own panels away at once.
fn slidesOut(menu: Menu) bool {
    return switch (menu) {
        .start, .emoji, .power_menu => true,
        else => false,
    };
}

fn offset(menu: Menu, position: Position, progress: f32) [2]i32 {
    if (menu == .power_menu) return .{ 0, geometry.slideOffset(progress, 16) };
    return geometry.taskbarSlide(progress, 20, position);
}

pub fn cancel(self: *Slide) void {
    self.* = .{};
}

/// `menu` is the open menu at `box`. `replaced`: something else, like a
/// notification, wants the picture now.
pub fn step(self: *Slide, menu: Menu, box: Box, tip: Box, replaced: bool, position: Position, now: i64, delay: *c_int) Frame {
    const still: Frame = .{ .box = box, .tip = tip };
    const curve = ui.anim.curveFor(.panel_slide);
    if (slides(menu) and box.width > 0) {
        if (self.menu != menu) self.anim = .{};
        if (self.menu != menu or self.leaving) self.anim.retargetTo(now, 1, curve);
        self.menu = menu;
        self.leaving = false;
        self.box = box;
        self.tip = tip;
        if (self.anim.settled(now)) return still;
    } else {
        if (menu != .none or replaced or !slidesOut(self.menu)) {
            self.cancel();
            return still;
        }
        if (!self.leaving) self.anim.retargetTo(now, 0, curve);
        self.leaving = true;
        if (self.anim.settled(now)) {
            self.cancel();
            return still;
        }
    }
    delay.* = if (delay.* <= 0) 16 else @min(delay.*, 16);
    const progress = std.math.clamp(self.anim.value(now), 0, 1);
    return .{ .box = self.box, .tip = self.tip, .offset = offset(self.menu, position, progress), .fade = 1 - progress, .retained = self.leaving };
}

test "native menu slide opens and closes as Classic does" {
    const t = std.testing;
    const before = ui.anim.currentSettings();
    defer ui.anim.applySettings(before);
    ui.anim.applySettings(.{ .reduced_motion = .off });
    const box: Box = .{ .x = 10, .y = 20, .width = 300, .height = 200 };
    const spring = ui.anim.curveFor(.panel_slide);
    var slide: Slide = .{};
    var delay: c_int = 0;
    // The first picture is a whole slide away and invisible.
    var frame = slide.step(.battery, box, .{}, false, .bottom, 1000, &delay);
    try t.expectEqual(Frame{ .box = box, .tip = .{}, .offset = .{ 0, 20 }, .fade = 1 }, frame);
    try t.expectEqual(@as(c_int, 16), delay);
    // Any instant is Classic's own curve, whatever the frame rate.
    var classic: ui.anim.Anim = .{};
    classic.retargetTo(1000, 1, spring);
    for ([_]i64{ 1004, 1011, 1040, 1075, 1100 }) |now| {
        frame = slide.step(.battery, box, .{}, false, .left, now, &delay);
        try t.expectEqual(1 - classic.value(now), frame.fade);
        try t.expectEqual(geometry.taskbarSlide(classic.value(now), 20, Position.left), frame.offset);
    }
    const end = 1000 + classic.settle_ms;
    delay = 0;
    try t.expectEqual(Frame{ .box = box, .tip = .{} }, slide.step(.battery, box, .{}, false, .bottom, end, &delay));
    try t.expectEqual(@as(c_int, 0), delay);
    // A taskbar panel is gone at once.
    try t.expectEqual(Frame{ .box = .{}, .tip = .{} }, slide.step(.none, .{}, .{}, false, .bottom, end + 5, &delay));
    try t.expectEqual(@as(c_int, 0), delay);

    // Start leaves with its last picture and turns round when reopened.
    _ = slide.step(.start, box, .{}, false, .top, 2000, &delay);
    _ = slide.step(.start, box, .{}, false, .top, 3000, &delay);
    frame = slide.step(.none, .{}, .{}, false, .top, 3000, &delay);
    try t.expect(frame.retained and frame.fade == 0 and std.meta.eql(frame.box, box));
    const half = slide.step(.none, .{}, .{}, false, .top, 3060, &delay);
    try t.expect(half.retained and half.fade > 0 and half.fade < 1 and half.offset[1] < 0);
    frame = slide.step(.start, box, .{}, false, .top, 3060, &delay);
    try t.expect(!frame.retained);
    try t.expectApproxEqAbs(half.fade, frame.fade, 0.001);
    // A notification does not wait for it, and neither does another menu.
    _ = slide.step(.none, .{}, .{}, false, .top, 3070, &delay);
    try t.expect(!slide.step(.none, box, .{}, true, .top, 3071, &delay).retained);
    // The power menu rises 16 px, wherever the taskbar is.
    try t.expectEqual([2]i32{ 0, 16 }, slide.step(.power_menu, box, .{}, false, .left, 4000, &delay).offset);
    // Off in the config: nothing moves.
    ui.anim.applySettings(.{ .enabled = false });
    slide.cancel();
    delay = 0;
    try t.expectEqual(Frame{ .box = box, .tip = .{} }, slide.step(.start, box, .{}, false, .bottom, 5000, &delay));
    try t.expectEqual(Frame{ .box = .{}, .tip = .{} }, slide.step(.none, .{}, .{}, false, .bottom, 5001, &delay));
    try t.expectEqual(@as(c_int, 0), delay);
}
