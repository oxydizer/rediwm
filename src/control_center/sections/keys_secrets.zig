//! Provider status and a protected prompt request; app secrets never enter Control Center.
const std = @import("std");
const i18n = @import("i18n");
const panel = @import("../panel.zig");
const keys = @import("keys.zig");
const Widget = @import("ui").layout.Widget;

fn changed(raw: ?*anyopaque) void {
    keys.owner(raw).refresh();
}

fn probe(cc: *panel.ControlCenter) void {
    cc.key_settings.provider.start(@import("memory").gpa, cc.server.wl_server.getEventLoop(), cc.server.environ.getPosix("DBUS_SESSION_BUS_ADDRESS"), cc, changed);
}

fn refresh(raw: ?*anyopaque, _: usize) void {
    const cc = keys.owner(raw);
    if (cc.key_settings.provider.status == .checking) return;
    probe(cc);
    cc.refresh();
}

fn openServices(raw: ?*anyopaque, _: usize) void {
    keys.owner(raw).selectPage(.services);
}

fn changePassword(raw: ?*anyopaque, _: usize) void {
    const cc = keys.owner(raw);
    const serial = cc.window.action_serial;
    if (!cc.server.state.vault_password_change_available or cc.key_settings.vault_change_pending) return;
    cc.key_settings.vault_change_failed = serial == 0;
    if (serial != 0) {
        cc.key_settings.vault_change_pending = true;
        cc.server.link.act(.{ .vault_password_change = serial }, passwordPrompted);
    }
    cc.refresh();
}

fn passwordPrompted(server: *@import("../Host.zig"), result: anyerror!void) void {
    const cc = server.input.open_control_center orelse return;
    cc.key_settings.vault_change_pending = false;
    cc.key_settings.vault_change_failed = if (result) |_| false else |_| true;
    cc.refresh();
}

pub fn card(self: *keys.Section, cc: *panel.ControlCenter, a: std.mem.Allocator) !Widget {
    if (self.provider.status == .idle) probe(cc);
    const status = switch (self.provider.status) {
        .idle, .checking => i18n.tr("Checking for a Secret Service provider…"),
        .running => i18n.tr("A Secret Service provider is running."),
        .activatable => i18n.tr("A Secret Service provider is available on demand."),
        .absent => i18n.tr("No Secret Service provider is available."),
        .unavailable => i18n.tr("Could not check the session bus."),
    };
    var label = keys.text(status, true);
    label.name = "keys_secret_provider_status";
    var children: std.ArrayList(Widget) = .empty;
    try children.appendSlice(a, &.{ panel.sectionTitle(i18n.tr("App Secrets")), label });
    if (!cc.server.config.secret_service_enabled) {
        try children.append(a, keys.text(i18n.tr("RediWM Secret Service startup is disabled."), true));
        try children.append(a, keys.button(cc, "keys_secret_services_link", i18n.tr("Open Services"), 0, false, openServices));
    }
    if (cc.server.config.secret_service_enabled) {
        try children.append(a, keys.button(cc, "keys_secret_change_password", i18n.tr("Change vault password"), 0,
            !cc.server.state.vault_password_change_available or self.vault_change_pending, changePassword));
        if (self.vault_change_failed) try children.append(a, keys.text(i18n.tr("Could not open password prompt"), true));
    }
    try children.append(a, keys.button(cc, "keys_secret_provider_refresh", i18n.tr("Refresh"), 0, self.provider.status == .checking, refresh));
    return keys.card(a, children.items);
}
