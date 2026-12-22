//! Read-only provider status; app secrets never enter Control Center.
const std = @import("std");
const i18n = @import("i18n");
const panel = @import("../panel.zig");
const keys = @import("keys.zig");
const Widget = @import("ui").layout.Widget;

fn changed(raw: ?*anyopaque) void {
    keys.owner(raw).refresh();
}

fn probe(cc: *panel.ControlCenter) void {
    if (cc.server.greeter_mode) return;
    cc.key_settings.provider.start(@import("../../main.zig").gpa, cc.server.wl_server.getEventLoop(), cc.server.environ.getPosix("DBUS_SESSION_BUS_ADDRESS"), cc, changed);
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
    try children.append(a, keys.button(cc, "keys_secret_provider_refresh", i18n.tr("Refresh"), 0, self.provider.status == .checking, refresh));
    return keys.card(a, children.items);
}
