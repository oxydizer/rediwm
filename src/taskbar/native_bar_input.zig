//! Native taskbar pointer dispatch and menu transitions.

const ui = @import("ui");
const native = @import("c_native");
const start_button = @import("start_button.zig");
const list = @import("window_list.zig");
const Bar = @import("native.zig");
const start_id = Bar.start_id;
const capture_id = Bar.capture_id;
const notice_id = Bar.notice_id;
const power_id = Bar.power_id;
const clock_id = Bar.clock_id;
const volume_id = Bar.volume_id;
const capture_folder_id = Bar.capture_folder_id;
const capture_dismiss_id = Bar.capture_dismiss_id;
const battery_id = Bar.battery_id;
const wifi_id = Bar.wifi_id;
const wired_id = Bar.wired_id;
const source_id = Bar.source_id;
const transfer_id = Bar.transfer_id;
const workspace_id = Bar.workspace_id;
const show_desktop_id = Bar.show_desktop_id;

/// Pure lookup using the same retained layout as pointer motion.
pub fn targetAt(self: *const Bar, x: f64, y: f64) u64 {
    return if (self.box.contains(x, y)) targetInside(self, x, y) else 0;
}

fn targetInside(self: *const Bar, x: f64, y: f64) u64 {
    const local_x = x - @as(f64, @floatFromInt(self.box.x));
    const local_y = y - @as(f64, @floatFromInt(self.box.y));
    var id: u64 = 0;
    for (self.chips.items) |chip| {
        if (chip.box.contains(local_x, local_y)) {
            id = chip.id;
            break;
        }
    }
    if (self.start_box.width > 0 and start_button.hitTest(local_x, local_y - @as(f64, @floatFromInt(self.start_box.y)), self.start_box.height, self.start_box.x, self.start_box.width)) id = start_id;
    if (self.capture_box.contains(local_x, local_y)) id = capture_id;
    if (self.capture_folder_box.contains(local_x, local_y)) id = capture_folder_id;
    if (self.capture_dismiss_box.contains(local_x, local_y)) id = capture_dismiss_id;
    if (self.notice_box.contains(local_x, local_y)) id = notice_id;
    if (self.transfer_box.contains(local_x, local_y)) id = transfer_id;
    if (self.workspace_box.contains(local_x, local_y)) id = workspace_id;
    if (self.power_box.contains(local_x, local_y)) id = power_id;
    if (self.clock_box.contains(local_x, local_y)) id = clock_id;
    if (self.volume_box.contains(local_x, local_y)) id = volume_id;
    if (self.battery_box.contains(local_x, local_y)) id = battery_id;
    if (self.wifi_box.contains(local_x, local_y)) id = wifi_id;
    if (self.wired_box.contains(local_x, local_y)) id = wired_id;
    if (self.source_box.contains(local_x, local_y)) id = source_id;
    if (self.lip_box.contains(local_x, local_y)) id = show_desktop_id;
    return id;
}

pub fn motion(self: *Bar, server: *anyopaque, x: f64, y: f64, inside: bool, changed: *bool) bool {
    self.pointer_x = @intFromFloat(@floor(x));
    self.pointer = .{ x, y };
    if (self.chip_drag != null) if (dragChip(self, server, x, y, inside)) |moved| {
        changed.* = moved;
        return true;
    };
    const hit = menuMotion(self, server, x, y, inside, changed);
    if (!inside) self.chip_preview.pressed = 0;
    const free = inside and self.activeMenu() == .none;
    const over = free and !hit and self.chip_preview.contains(x, y);
    const chip = if (free and hit) for (self.chips.items) |item| {
        if (item.id == self.hover) break item.id;
    } else 0 else 0;
    if (self.chip_preview.motion(self, server, chip, over, ui.anim.nowMs())) changed.* = true;
    return hit or over;
}

/// The held chip follows the pointer, also outside the bar. Null while it may
/// still be a click, and once something else has the pointer.
fn dragChip(self: *Bar, server: *anyopaque, x: f64, y: f64, inside: bool) ?bool {
    const drag = &self.chip_drag.?;
    if (!inside or self.activeMenu() != .none) {
        self.chip_drag = null;
        return null;
    }
    var changed = false;
    if (!drag.active) {
        if (!list.dragThresholdCrossed(drag.x, drag.y, x, y)) return null;
        drag.active = true;
        self.pressed = 0;
        changed = true;
    }
    const id = drag.id;
    if (self.hover != id) changed = true;
    self.hover = id;
    if (reorder(self, server, id, x, y) catch false) changed = true;
    self.dirty = self.dirty or changed;
    return changed;
}

fn reorder(self: *Bar, server: *anyopaque, id: u64, x: f64, y: f64) !bool {
    const side = self.position.vertical();
    const allocator = @import("std").heap.c_allocator;
    const slots = try allocator.alloc(native.struct_desktop_chip_slot, self.chips.items.len);
    defer allocator.free(slots);
    var count: usize = 0;
    // A chip that does not fit has no place to drop at.
    for (self.chips.items) |chip| if (chip.box.width > 0) {
        slots[count] = .{ .id = chip.id, .x = @floatFromInt(if (side) chip.box.y else chip.box.x), .width = @floatFromInt(if (side) chip.box.height else chip.box.width) };
        count += 1;
    };
    const axis = if (side) y - @as(f64, @floatFromInt(self.box.y)) else x - @as(f64, @floatFromInt(self.box.x));
    if (!native.desktop_chip_drag(server, id, slots.ptr, count, axis)) return false;
    // The next motion may come before the bar's next step.
    try self.refreshWindows(server);
    self.arrange();
    return true;
}

fn menuMotion(self: *Bar, server: *anyopaque, x: f64, y: f64, inside: bool, changed: *bool) bool {
    const menu = self.activeMenu();
    if (menu == .window_menu and self.window_menu.xdg) {
        changed.* = self.window_menu.motion(x, y, inside) or self.hover != 0;
        self.hover = 0;
        self.dirty = self.dirty or changed.*;
        return inside;
    }
    if (menu == .picker) {
        changed.* = self.picker.motion(x, y, inside, server);
        self.dirty = self.dirty or changed.*;
        return inside;
    }
    const hit = inside and self.box.contains(x, y);
    const id = if (hit) targetInside(self, x, y) else 0;
    const tray_changed = self.tray.motion(x, y, self.box, inside and (menu == .none or menu == .tray));
    const notices_changed = self.notices.motion(x, y, inside and menu.allowsNotices());
    const menu_changed = switch (menu) {
        .none, .picker, .tray, .notices => false,
        inline else => |active| @field(self, @tagName(active)).motion(x, y, inside),
    };
    changed.* = menu_changed or notices_changed or tray_changed or id != self.hover or (!inside and self.pressed != 0);
    if (!inside) self.pressed = 0;
    self.hover = id;
    self.dirty = self.dirty or changed.*;
    return hit or (inside and (self.menuOpen() or self.notices.pointer != null));
}

pub fn button(self: *Bar, server: *anyopaque, code: u32, pressed: bool, app: *@import("../desktop/app.zig").App) u64 {
    if (self.chip_drag) |drag| {
        if (code != 0x110 or pressed) return 0;
        self.chip_drag = null;
        self.pressed = 0;
        self.dirty = true;
        return if (drag.active or self.activeMenu() != .none) 0 else drag.id;
    }
    if (self.chip_preview.button(self, server, code == 0x110, pressed)) {
        self.pressed = 0;
        return 0;
    }
    const menu = self.activeMenu();
    if (menu == .picker or menu == .emoji) {
        if (menu == .picker) {
            if (self.picker.pointer) |point| _ = self.picker.motion(@floatFromInt(point.x), @floatFromInt(point.y), true, server);
            self.picker.button(code, pressed);
        } else self.emoji.button(code, pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if ((menu == .tray or menu == .none) and self.tray.button(code, pressed)) {
        self.pressed = 0;
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (menu == .window_menu) {
        self.window_menu.button(server, code, pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    const primary = 0x110;
    const secondary = 0x111;
    const middle = 0x112;
    if (code == secondary) {
        if (menu != .none or !pressed) return 0;
        for (self.chips.items) |chip| {
            if (chip.id != self.hover or chip.box.width <= 0) continue;
            self.pressed = 0;
            const box = self.outputBox(chip.box);
            if (self.window_menu.show(server, chip.id, .{ .x = self.pointer_x, .y = box.y + @divTrunc(box.height, 2) }, self.position, self.work, null)) {
                self.layoutMenu();
                self.dirty = true;
            }
            break;
        }
        return 0;
    }
    if (code == middle and self.hover == volume_id and (menu == .none or menu == .volume)) {
        if (pressed) if (self.volume.service) |service| {
            self.audio_feedback = service.hardware(.volume_mute);
        };
        self.dirty = true;
        return 0;
    }
    // Like Classic, request a polite close on the chip's middle press.
    // The seat claims the matching release and validates this is its first
    // button. Do not send a close from a stale hover or over a popup.
    if (code == middle) {
        if (!pressed or menu != .none or !self.visible or self.pressed != 0 or
            self.notices.pointer != null or self.notices.pressed != null or
            targetAt(self, self.pointer[0], self.pointer[1]) != self.hover) return 0;
        for (self.chips.items) |chip| {
            if (chip.id == self.hover and chip.box.width > 0 and chip.box.height > 0) return chip.id;
        }
        return 0;
    }
    if (code != primary) return 0;
    if (menu != .none or self.notices.pointer != null or self.notices.pressed != null) {
        switch (menu) {
            .picker, .emoji, .tray, .window_menu => return 0,
            .workspace_menu => self.workspace_selection = self.workspace_menu.button(pressed),
            .transfers => {
                if (pressed and self.transfers.pointer == null) self.transfers.dismiss() else if (self.transfer_model) |model| self.transfer_intent = self.transfers.button(model, pressed);
            },
            .start => {
                self.start.button(app, pressed);
                self.runMenuRequests();
            },
            .volume => {
                self.volume.button(pressed);
                self.runMenuRequests();
            },
            .network => {
                self.network.button(pressed);
                self.runMenuRequests();
            },
            .none, .notices => {
                _ = self.notices.click(pressed);
                self.pressed = 0;
            },
            inline else => |active| @field(self, @tagName(active)).button(pressed),
        }
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    const last = self.pressed;
    self.pressed = if (pressed) self.hover else 0;
    self.dirty = true;
    if (pressed) for (self.chips.items) |chip| {
        if (chip.id == self.hover) self.chip_drag = .{ .id = chip.id, .x = self.pointer[0], .y = self.pointer[1] };
    };
    if (pressed or last != self.hover) return 0;
    if (last == capture_folder_id) {
        if (self.capture_history) |history| if (history.path()) |path| {
            _ = app.worker.revealCapture(path);
        };
        return 0;
    }
    if (last == capture_dismiss_id) {
        if (self.capture_history) |history| {
            _ = history.dismiss();
        }
        return 0;
    }
    if (last == capture_id) {
        if (self.recording_status != .idle) {
            if (self.recording) |rec| rec.stop();
        } else native.desktop_stop_capture(server);
        return 0;
    }
    if (last == show_desktop_id) {
        _ = self.peek.end();
        _ = native.desktop_show_desktop(server);
        return 0;
    }
    if (last == workspace_id) {
        self.workspace_menu.show(self.workspace_state);
        self.layoutMenu();
        return 0;
    }
    if (last == transfer_id) {
        if (self.transfer_model) |model| self.transfers.show(model, self.transfer_epoch);
        self.layoutMenu();
        return 0;
    }
    if (last == volume_id) {
        self.volume.show();
        self.layoutMenu();
        return 0;
    }
    if (last == source_id) {
        self.sources.show();
        self.layoutMenu();
        return 0;
    }
    if (last == wifi_id or last == wired_id) {
        self.network.settings_available = self.settings_app != null;
        self.network.show(if (last == wifi_id) .wifi else .wired);
        self.layoutMenu();
        return 0;
    }
    if (last == battery_id) {
        self.battery.show();
        self.layoutMenu();
        return 0;
    }
    if (last == clock_id) {
        self.calendar.show();
        self.layoutMenu();
        return 0;
    }
    if (last == power_id) {
        self.openPower();
        return 0;
    }
    if (last == notice_id) {
        self.notices.show();
        self.layoutMenu();
        return 0;
    }
    if (last != start_id) return last;
    self.start.show(app);
    self.layoutMenu();
    return 0;
}

pub fn runMenuRequests(self: *Bar) void {
    if (self.start.settings_requested) {
        self.start.settings_requested = false;
        self.openSettings(.general);
    } else if (self.volume.settings_requested) {
        self.volume.settings_requested = false;
        self.openSettings(.audio);
    } else if (self.network.settings_requested) {
        self.network.settings_requested = false;
        self.openSettings(.network);
    } else if (self.start.power_requested) {
        self.start.power_requested = false;
        self.openPower();
    }
}

pub fn openSettings(self: *Bar, page: @import("../ipc/protocol_settings.zig").Page) void {
    self.dismiss();
    if (self.settings_app) |app| {
        self.layoutMenu();
        self.dirty = true;
        return app.open(app.context, page);
    }
    // The interim retained panel is only available for these three pages.
    switch (page) {
        .general => self.settings.show(.general),
        .audio => self.settings.show(.audio),
        .input => self.settings.show(.input),
        else => {},
    }
    self.layoutMenu();
    self.dirty = true;
}

pub fn openPower(self: *Bar) void {
    self.dismiss();
    self.power_menu.show();
    self.layoutMenu();
    self.dirty = true;
}

test "middle press returns only the actual visible taskbar chip" {
    const t = @import("std").testing;
    var bar: Bar = .{ .visible = true, .box = .{ .y = 100, .width = 500, .height = 36 } };
    defer bar.chips.deinit(t.allocator);
    try bar.chips.append(t.allocator, .{ .id = 7, .box = .{ .x = 50, .width = 100, .height = 36 }, .title = "", .app_id = "", .active = false, .minimized = false });
    var app: @import("../desktop/app.zig").App = undefined;
    var server: u64 = 0;
    bar.pointer = .{ 80, 118 };
    bar.hover = 7;
    try t.expectEqual(@as(u64, 7), button(&bar, &server, 0x112, true, &app));
    try t.expectEqual(@as(u64, 0), button(&bar, &server, 0x112, false, &app));
    try t.expect(bar.chip_drag == null and bar.pressed == 0);
    // The preview takes the press before the chip.
    bar.chip_preview.shown = 7;
    bar.chip_preview.over = true;
    try t.expectEqual(@as(u64, 0), button(&bar, &server, 0x112, true, &app));
    try t.expectEqual(@as(u64, 0), button(&bar, &server, 0x112, false, &app));
    bar.chip_preview.cancel();
    // A stale hovered id, a hidden bar and a control occupying that
    // location are all refused, even if the chip still exists in the list.
    bar.pointer = .{ 350, 118 };
    try t.expectEqual(@as(u64, 0), button(&bar, &server, 0x112, true, &app));
    bar.pointer = .{ 80, 118 };
    bar.visible = false;
    try t.expectEqual(@as(u64, 0), button(&bar, &server, 0x112, true, &app));
    bar.visible = true;
    bar.volume_box = .{ .x = 50, .width = 100, .height = 36 };
    bar.hover = volume_id;
    try t.expectEqual(@as(u64, 0), button(&bar, &server, 0x112, true, &app));
}
