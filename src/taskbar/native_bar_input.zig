//! Native taskbar pointer dispatch and menu transitions.

const native = @import("c_native");
const start_button = @import("start_button.zig");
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

pub fn motion(self: *Bar, server: *anyopaque, x: f64, y: f64, inside: bool, changed: *bool) bool {
    if (self.picker.open) {
        changed.* = self.picker.motion(x, y, inside, server);
        self.dirty = self.dirty or changed.*;
        return inside;
    }
    const hit = inside and self.box.contains(x, y);
    const local_x = x - @as(f64, @floatFromInt(self.box.x));
    const local_y = y - @as(f64, @floatFromInt(self.box.y));
    var id: u64 = 0;
    if (hit) for (self.chips.items) |chip| {
        if (chip.box.contains(local_x, local_y)) {
            id = chip.id;
            break;
        }
    };
    if (hit and self.start_box.width > 0 and start_button.hitTest(local_x, local_y - @as(f64, @floatFromInt(self.start_box.y)), self.start_box.height, self.start_box.x, self.start_box.width)) id = start_id;
    if (hit and self.capture_box.contains(local_x, local_y)) id = capture_id;
    if (hit and self.capture_folder_box.contains(local_x, local_y)) id = capture_folder_id;
    if (hit and self.capture_dismiss_box.contains(local_x, local_y)) id = capture_dismiss_id;
    if (hit and self.notice_box.contains(local_x, local_y)) id = notice_id;
    if (hit and self.transfer_box.contains(local_x, local_y)) id = transfer_id;
    if (hit and self.workspace_box.contains(local_x, local_y)) id = workspace_id;
    const workspace_changed = self.workspace_menu.motion(x, y, inside);
    const transfer_changed = self.transfers.motion(x, y, inside);
    if (hit and self.power_box.contains(local_x, local_y)) id = power_id;
    if (hit and self.clock_box.contains(local_x, local_y)) id = clock_id;
    if (hit and self.volume_box.contains(local_x, local_y)) id = volume_id;
    if (hit and self.battery_box.contains(local_x, local_y)) id = battery_id;
    const battery_changed = self.battery.motion(x, y, inside);
    if (hit and self.wifi_box.contains(local_x, local_y)) id = wifi_id;
    if (hit and self.wired_box.contains(local_x, local_y)) id = wired_id;
    const network_changed = self.network.motion(x, y, inside);
    if (hit and self.source_box.contains(local_x, local_y)) id = source_id;
    const source_changed = self.sources.motion(x, y, inside);
    const tray_changed = self.tray.motion(x, y, self.box, inside and (!self.menuOpen() or self.tray.open()));
    const center_changed = self.notices.motion(x, y, inside and !self.workspace_menu.open and !self.transfers.open and !self.start.open and !self.power_menu.open and !self.emoji.open and !self.calendar.open and !self.volume.open and !self.battery.open and !self.network.open and !self.sources.open and !self.tray.open() and !self.settings.open);
    const power_changed = self.power_menu.motion(x, y, inside);
    const emoji_changed = self.emoji.motion(x, y, inside);
    const calendar_changed = self.calendar.motion(x, y, inside);
    const volume_changed = self.volume.motion(x, y, inside);
    const settings_changed = self.settings.motion(x, y, inside);
    changed.* = self.start.motion(x, y, inside) or workspace_changed or transfer_changed or center_changed or power_changed or emoji_changed or calendar_changed or volume_changed or network_changed or battery_changed or source_changed or tray_changed or settings_changed or id != self.hover or (!inside and self.pressed != 0);
    if (!inside) self.pressed = 0;
    self.hover = id;
    self.dirty = self.dirty or changed.*;
    return hit or (inside and (self.menuOpen() or self.notices.pointer != null));
}

pub fn button(self: *Bar, server: *anyopaque, code: u32, pressed: bool, app: *@import("../desktop/app.zig").App) u64 {
    if (self.picker.open) {
        if (self.picker.pointer) |p| _ = self.picker.motion(@floatFromInt(p.x), @floatFromInt(p.y), true, server);
        self.picker.button(code, pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.emoji.open) {
        self.emoji.button(code, pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if ((self.tray.open() or !self.menuOpen()) and self.tray.button(code, pressed)) {
        self.pressed = 0;
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    const primary = 0x110;
    if (code == 0x112 and self.hover == volume_id and (!self.menuOpen() or self.volume.open)) {
        if (pressed) if (self.volume.service) |service| {
            self.audio_feedback = service.hardware(.volume_mute);
        };
        self.dirty = true;
        return 0;
    }
    if (code != primary) return 0;
    if (self.workspace_menu.open) {
        self.workspace_selection = self.workspace_menu.button(pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.transfers.open) {
        if (pressed and self.transfers.pointer == null) self.transfers.dismiss() else if (self.transfer_model) |model| self.transfer_intent = self.transfers.button(model, pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.settings.open) {
        self.settings.button(pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.volume.open) {
        self.volume.button(pressed);
        self.runMenuRequests();
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.sources.open) {
        self.sources.button(pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.network.open) {
        self.network.button(pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.battery.open) {
        self.battery.button(pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.calendar.open) {
        self.calendar.button(pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.power_menu.open) {
        self.power_menu.button(pressed);
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.start.open) {
        self.start.button(app, pressed);
        self.runMenuRequests();
        self.layoutMenu();
        self.dirty = true;
        return 0;
    }
    if (self.notices.open or self.notices.pointer != null or self.notices.pressed != null) {
        if (self.notices.click(pressed)) {
            self.pressed = 0;
            self.layoutMenu();
            self.dirty = true;
            return 0;
        }
    }
    const last = self.pressed;
    self.pressed = if (pressed) self.hover else 0;
    self.dirty = true;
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
    } else if (self.start.power_requested) {
        self.start.power_requested = false;
        self.openPower();
    }
}

pub fn openSettings(self: *Bar, page: @import("native_settings.zig").Page) void {
    self.dismiss();
    self.settings.show(page);
    self.layoutMenu();
    self.dirty = true;
}

pub fn openPower(self: *Bar) void {
    self.start.dismiss();
    self.notices.dismiss();
    self.calendar.dismiss();
    self.volume.dismiss();
    self.battery.dismiss();
    self.network.dismiss();
    self.sources.dismiss();
    self.tray.dismiss();
    self.settings.dismiss();
    self.power_menu.show();
    self.layoutMenu();
    self.dirty = true;
}
